-- 020_order_stok.sql : order kiriman, jual langsung (kasir), stok roti beku
-- Semua penulisan lewat fungsi di bawah; tabelnya hanya bisa dibaca staf.

create type jenis_pesanan  as enum ('kiriman','langsung');
create type status_pesanan as enum ('baru','terkirim','batal');
create type jenis_mutasi   as enum ('produksi','jual','terbuang','hitung');
insert into penomoran(awalan) values ('ORD'),('STR');

create table pesanan (
  id             uuid primary key default gen_random_uuid(),
  nomor          text unique not null,
  kunci          uuid not null,
  jenis          jenis_pesanan not null,
  pelanggan_id   uuid not null references pelanggan(id),
  tgl_kirim      date not null,
  status         status_pesanan not null default 'baru',
  mendadak       boolean not null default false,
  biaya_tambahan numeric not null default 0 check (biaya_tambahan >= 0),
  total          numeric not null default 0 check (total >= 0),
  cara_bayar     cara_bayar not null,
  lunas          boolean not null default false,
  lunas_pada     timestamptz,
  jatuh_tempo    date,
  catatan        text,
  alasan_batal   text,
  dibuat_oleh    uuid default auth.uid(),
  dibuat         timestamptz not null default now(),
  constraint pesanan_kunci_key unique (kunci)
);
create unique index satu_order_per_hari on pesanan (pelanggan_id, tgl_kirim) where jenis = 'kiriman' and status <> 'batal';
create index pesanan_tgl on pesanan (tgl_kirim);

create table pesanan_baris (
  id         bigint generated always as identity primary key,
  pesanan_id uuid not null references pesanan(id),
  produk_id  uuid not null references produk(id),
  qty        int  not null check (qty > 0),
  harga_pack numeric not null check (harga_pack >= 0),
  unique (pesanan_id, produk_id)
);

create table mutasi_stok (
  id         bigint generated always as identity primary key,
  kunci      uuid unique,
  produk_id  uuid not null references produk(id),
  jenis      jenis_mutasi not null,
  qty        int not null check (qty <> 0),
  pesanan_id uuid references pesanan(id),
  catatan    text,
  oleh       uuid default auth.uid(),
  waktu      timestamptz not null default now()
);
create index mutasi_produk on mutasi_stok (produk_id);

create view stok_beku with (security_invoker = on) as
  select p.id as produk_id, coalesce(sum(m.qty), 0)::int as sisa
  from produk p left join mutasi_stok m on m.produk_id = p.id
  where p.jenis = 'beku' group by p.id;

-- ---------- simpan order (baru atau ubah) ----------
create function simpan_pesanan(p_kunci uuid, p_jenis jenis_pesanan, p_pelanggan uuid, p_tgl_kirim date, p_cara_bayar cara_bayar,
  p_baris jsonb, p_catatan text default null, p_kena_biaya boolean default false, p_id uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_id uuid; skr timestamp := now() at time zone 'Asia/Makassar'; hari date; jam int;
  a aturan; c pelanggan; r record; v_mendadak boolean := false; v_total numeric := 0; v_pack int := 0; v_biaya numeric := 0;
  ada_beku boolean := false; ada_segar boolean := false; v_con text;
begin
  hari := skr::date; jam := extract(hour from skr);
  if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin membuat order.' using errcode = '42501'; end if;
  if p_id is null then
    select id into v_id from pesanan where kunci = p_kunci;
    if found then return v_id; end if;
  end if;
  select * into c from pelanggan where id = p_pelanggan and aktif;
  if not found then raise exception 'Pelanggan tidak ditemukan atau nonaktif.'; end if;
  if p_baris is null or jsonb_typeof(p_baris) <> 'array' or jsonb_array_length(p_baris) = 0 then raise exception 'Order belum berisi produk.'; end if;
  if (select count(*) <> count(distinct x.produk_id) from jsonb_to_recordset(p_baris) x(produk_id uuid, qty int)) then raise exception 'Ada produk yang tertulis dua kali.'; end if;
  select * into a from aturan limit 1;
  if p_jenis = 'langsung' then
    p_tgl_kirim := hari;
    if p_cara_bayar = 'ditagih' then raise exception 'Jual langsung harus tunai atau transfer.'; end if;
  elsif p_tgl_kirim is null or p_tgl_kirim < hari then raise exception 'Tanggal kirim sudah lewat.';
  end if;
  for r in select x.produk_id, x.qty, p.jenis, p.aktif, p.nama
           from jsonb_to_recordset(p_baris) x(produk_id uuid, qty int) left join produk p on p.id = x.produk_id loop
    if r.nama is null then raise exception 'Ada produk yang tidak dikenal.'; end if;
    if not r.aktif then raise exception 'Produk % sudah nonaktif.', r.nama; end if;
    if r.qty is null or r.qty < 1 then raise exception 'Jumlah % harus minimal 1 pack.', r.nama; end if;
    v_total := v_total + r.qty * harga_untuk(p_pelanggan, r.produk_id, p_tgl_kirim);
    v_pack := v_pack + r.qty;
    if r.jenis = 'beku' then ada_beku := true; else ada_segar := true; end if;
  end loop;
  if p_jenis = 'kiriman' then
    v_mendadak := p_tgl_kirim = hari
      or (p_tgl_kirim = hari + 1 and ((ada_beku and jam >= a.jam_batas_beku) or (ada_segar and jam >= a.jam_batas_segar)));
    if v_mendadak and p_kena_biaya and a.biaya_jenis is not null then
      v_biaya := case a.biaya_jenis when 'persen' then round(v_total * a.biaya_nilai / 100) when 'nominal' then a.biaya_nilai else a.biaya_nilai * v_pack end;
    end if;
  end if;
  if p_id is null then
    begin
      insert into pesanan(nomor, kunci, jenis, pelanggan_id, tgl_kirim, status, mendadak, biaya_tambahan, total, cara_bayar, lunas, lunas_pada, jatuh_tempo, catatan)
      values (kode_berikut(case p_jenis when 'kiriman' then 'ORD' else 'STR' end), p_kunci, p_jenis, p_pelanggan, p_tgl_kirim,
        case p_jenis when 'langsung' then 'terkirim'::status_pesanan else 'baru' end, v_mendadak, v_biaya, v_total + v_biaya, p_cara_bayar,
        p_jenis = 'langsung', case when p_jenis = 'langsung' then now() end,
        case when p_cara_bayar = 'ditagih' then p_tgl_kirim + c.tempo_hari end, nullif(btrim(p_catatan), ''))
      returning id into v_id;
    exception when unique_violation then
      get stacked diagnostics v_con = constraint_name;
      if v_con = 'pesanan_kunci_key' then select id into v_id from pesanan where kunci = p_kunci; return v_id; end if;
      if v_con = 'satu_order_per_hari' then raise exception 'Pelanggan ini sudah punya order untuk tanggal itu. Ubah order yang sudah ada.'; end if;
      raise;
    end;
  else
    begin
      update pesanan set pelanggan_id = p_pelanggan, tgl_kirim = p_tgl_kirim, mendadak = v_mendadak, biaya_tambahan = v_biaya, total = v_total + v_biaya,
        cara_bayar = p_cara_bayar, jatuh_tempo = case when p_cara_bayar = 'ditagih' then p_tgl_kirim + c.tempo_hari end, catatan = nullif(btrim(p_catatan), '')
      where id = p_id and status = 'baru' and jenis = 'kiriman' returning id into v_id;
    exception when unique_violation then
      raise exception 'Pelanggan ini sudah punya order untuk tanggal itu. Ubah order yang sudah ada.';
    end;
    if v_id is null then raise exception 'Order ini sudah diproses dan tidak bisa diubah lagi.'; end if;
    delete from pesanan_baris where pesanan_id = v_id;
  end if;
  insert into pesanan_baris(pesanan_id, produk_id, qty, harga_pack)
  select v_id, x.produk_id, x.qty, harga_untuk(p_pelanggan, x.produk_id, p_tgl_kirim) from jsonb_to_recordset(p_baris) x(produk_id uuid, qty int);
  if p_jenis = 'langsung' then
    insert into mutasi_stok(produk_id, jenis, qty, pesanan_id)
    select b.produk_id, 'jual', -b.qty, v_id from pesanan_baris b join produk p on p.id = b.produk_id where b.pesanan_id = v_id and p.jenis = 'beku';
  end if;
  return v_id;
end $$;

-- ---------- terkirim, lunas, batal ----------
create function ubah_status_pesanan(p_id uuid, p_aksi text, p_alasan text default null) returns void
language plpgsql security definer set search_path = public as $$
declare o pesanan;
begin
  if p_aksi = 'terkirim' then
    if not punya('operasional','pengirim','pengelola') then raise exception 'Bagianmu tidak punya izin.' using errcode = '42501'; end if;
    update pesanan set status = 'terkirim' where id = p_id and status = 'baru' returning * into o;
    if not found then raise exception 'Order ini sudah diproses.'; end if;
    insert into mutasi_stok(produk_id, jenis, qty, pesanan_id)
    select b.produk_id, 'jual', -b.qty, p_id from pesanan_baris b join produk p on p.id = b.produk_id where b.pesanan_id = p_id and p.jenis = 'beku';
  elsif p_aksi = 'lunas' then
    if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin.' using errcode = '42501'; end if;
    update pesanan set lunas = true, lunas_pada = now() where id = p_id and status <> 'batal' and not lunas;
    if not found then raise exception 'Order ini sudah lunas atau sudah dibatalkan.'; end if;
  elsif p_aksi = 'batal' then
    if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin.' using errcode = '42501'; end if;
    if nullif(btrim(p_alasan), '') is null then raise exception 'Alasan pembatalan wajib diisi.'; end if;
    select * into o from pesanan where id = p_id for update;
    if not found or o.status = 'batal' then raise exception 'Order ini sudah dibatalkan.'; end if;
    update pesanan set status = 'batal', lunas = false, lunas_pada = null, alasan_batal = btrim(p_alasan) where id = p_id;
    if o.status = 'terkirim' then
      insert into mutasi_stok(produk_id, jenis, qty, pesanan_id, catatan)
      select m.produk_id, 'jual', -m.qty, p_id, 'Pembatalan ' || o.nomor from mutasi_stok m where m.pesanan_id = p_id;
    end if;
  else raise exception 'Aksi tidak dikenal.';
  end if;
end $$;

-- ---------- stok roti beku: produksi masuk, terbuang, hitung fisik ----------
create function catat_stok(p_kunci uuid, p_produk uuid, p_jenis jenis_mutasi, p_qty int, p_catatan text default null) returns int
language plpgsql security definer set search_path = public as $$
declare v_sisa int; v_ubah int;
begin
  if not punya('operasional','produksi','pengelola') then raise exception 'Bagianmu tidak punya izin mencatat stok.' using errcode = '42501'; end if;
  if exists (select 1 from mutasi_stok where kunci = p_kunci) then return (select sisa from stok_beku where produk_id = p_produk); end if;
  if not exists (select 1 from produk where id = p_produk and jenis = 'beku') then raise exception 'Stok hanya dicatat untuk roti beku.'; end if;
  perform 1 from produk where id = p_produk for update;
  select coalesce(sum(qty), 0) into v_sisa from mutasi_stok where produk_id = p_produk;
  if p_jenis = 'produksi' then
    if p_qty is null or p_qty < 1 then raise exception 'Jumlah produksi minimal 1 pack.'; end if; v_ubah := p_qty;
  elsif p_jenis = 'terbuang' then
    if p_qty is null or p_qty < 1 then raise exception 'Jumlah terbuang minimal 1 pack.'; end if; v_ubah := -p_qty;
  elsif p_jenis = 'hitung' then
    if p_qty is null or p_qty < 0 then raise exception 'Hasil hitung tidak boleh kurang dari 0.'; end if; v_ubah := p_qty - v_sisa;
    if v_ubah = 0 then return v_sisa; end if;
    p_catatan := 'Hitung fisik: ' || p_qty || ' pack, tercatat ' || v_sisa || coalesce('. ' || nullif(btrim(p_catatan), ''), '');
  else raise exception 'Jenis catatan stok tidak dikenal.';
  end if;
  insert into mutasi_stok(kunci, produk_id, jenis, qty, catatan) values (p_kunci, p_produk, p_jenis, v_ubah, nullif(btrim(p_catatan), ''));
  return v_sisa + v_ubah;
end $$;

-- ---------- pengaman, riwayat, akses ----------
create trigger pesanan_log after insert or update on pesanan for each row execute function catat_perubahan();
create trigger pesanan_tanpa_hapus before delete on pesanan for each row execute function tolak_hapus();
create trigger mutasi_kunci before delete or update on mutasi_stok for each row execute function tolak_hapus();

alter table pesanan enable row level security;
alter table pesanan_baris enable row level security;
alter table mutasi_stok enable row level security;
create policy pesanan_baca on pesanan       for select using (cardinality(bagian_saya()) > 0);
create policy baris_baca   on pesanan_baris for select using (cardinality(bagian_saya()) > 0);
create policy mutasi_baca  on mutasi_stok   for select using (cardinality(bagian_saya()) > 0);

revoke all on pesanan, pesanan_baris, mutasi_stok, stok_beku from anon;
revoke insert, update, delete, truncate on pesanan, pesanan_baris, mutasi_stok from authenticated;
grant select on pesanan, pesanan_baris, mutasi_stok, stok_beku to authenticated;
revoke execute on function simpan_pesanan(uuid, jenis_pesanan, uuid, date, cara_bayar, jsonb, text, boolean, uuid), ubah_status_pesanan(uuid, text, text), catat_stok(uuid, uuid, jenis_mutasi, int, text) from public, anon;
grant execute on function simpan_pesanan(uuid, jenis_pesanan, uuid, date, cara_bayar, jsonb, text, boolean, uuid), ubah_status_pesanan(uuid, text, text), catat_stok(uuid, uuid, jenis_mutasi, int, text) to authenticated;
