-- 140_produksi_harian.sql : hasil produksi per hari (jadi dan gagal). Hasil jadi roti beku otomatis menambah stok.
-- Roti yang gagal tidak pernah masuk freezer, jadi hanya dicatat dan tidak mengurangi stok. (Roti rusak dari freezer tetap lewat "Terbuang".)
create table produksi_harian (
  id           bigint generated always as identity primary key,
  kunci        uuid not null,
  tgl          date not null,
  produk_id    uuid not null references produk(id),
  jenis        text not null check (jenis in ('jadi','gagal')),
  qty          int not null check (qty > 0),
  satuan       text not null,
  alasan       text,
  mutasi_id    bigint references mutasi_stok(id),
  sudah_dihitung boolean not null default false,
  batal        boolean not null default false,
  alasan_batal text,
  dibatalkan_oleh uuid,
  oleh         uuid default auth.uid(),
  waktu        timestamptz not null default now(),
  unique (kunci, produk_id)
);
create index produksi_tgl on produksi_harian (tgl);

create function catat_produksi(p_kunci uuid, p_tgl date, p_jenis text, p_baris jsonb, p_alasan text default null, p_sudah_dihitung boolean default null) returns int
language plpgsql security definer set search_path = public as $$
declare hari date := (now() at time zone 'Asia/Makassar')::date; r record; h date; v_mut bigint; v_sudah boolean; n int := 0;
begin
  if not punya('operasional','produksi','pengelola') then raise exception 'Bagianmu tidak punya izin mencatat produksi.' using errcode = '42501'; end if;
  if p_kunci is null then raise exception 'Kunci pencatatan kosong. Muat ulang halaman.'; end if;
  perform pg_advisory_xact_lock(hashtext(p_kunci::text));
  select count(*) into n from produksi_harian where kunci = p_kunci; if n > 0 then return n; end if;
  if p_jenis is null or p_jenis not in ('jadi','gagal') then raise exception 'Jenis catatan produksi tidak dikenal.'; end if;
  if p_tgl is null or p_tgl > hari then raise exception 'Tanggal produksi tidak boleh lewat dari hari ini.'; end if;
  if p_tgl < hari - 7 then raise exception 'Tanggal produksi paling lama 7 hari yang lalu.'; end if;
  if p_baris is null or jsonb_typeof(p_baris) <> 'array' or jsonb_array_length(p_baris) = 0 then raise exception 'Isi jumlah minimal satu produk.'; end if;
  if (select count(*) <> count(distinct x.produk_id) from jsonb_to_recordset(p_baris) x(produk_id uuid, qty int)) then raise exception 'Ada produk yang tertulis dua kali.'; end if;
  for r in select x.produk_id, x.qty, p.nama, p.jenis, p.satuan_jual from jsonb_to_recordset(p_baris) x(produk_id uuid, qty int) left join produk p on p.id = x.produk_id order by x.produk_id loop
    if r.nama is null then raise exception 'Ada produk yang tidak dikenal.'; end if;
    if r.qty is null or r.qty < 1 then raise exception 'Jumlah % harus minimal 1.', r.nama; end if;
    v_mut := null; v_sudah := false;
    if p_jenis = 'jadi' and r.jenis = 'beku' then
      perform 1 from produk where id = r.produk_id for update;
      -- hitung freezer sesudah roti dibuat sudah memuat roti itu, jadi jangan ditambahkan lagi
      select max((waktu at time zone 'Asia/Makassar')::date) into h from mutasi_stok where produk_id = r.produk_id and jenis = 'hitung';
      if h > p_tgl then v_sudah := true;
      elsif h = p_tgl then
        if p_sudah_dihitung is null then raise exception 'Freezer sudah dihitung di tanggal itu. Pilih dulu apakah roti ini sudah ikut terhitung.'; end if;
        v_sudah := p_sudah_dihitung;
      end if;
      if not v_sudah then
        insert into mutasi_stok(produk_id, jenis, qty, catatan) values (r.produk_id, 'produksi', r.qty, 'Produksi ' || to_char(p_tgl, 'DD-MM-YYYY')) returning id into v_mut;
      end if;
    end if;
    insert into produksi_harian(kunci, tgl, produk_id, jenis, qty, satuan, alasan, mutasi_id, sudah_dihitung)
    values (p_kunci, p_tgl, r.produk_id, p_jenis, r.qty, case when p_jenis = 'gagal' then 'lembar' else r.satuan_jual end, nullif(btrim(p_alasan), ''), v_mut, v_sudah);
    n := n + 1;
  end loop;
  return n;
end $$;

create function batal_produksi(p_id bigint, p_alasan text) returns void
language plpgsql security definer set search_path = public as $$
declare x produksi_harian;
begin
  if not punya('operasional','produksi','pengelola') then raise exception 'Bagianmu tidak punya izin membatalkan catatan ini.' using errcode = '42501'; end if;
  if nullif(btrim(p_alasan), '') is null then raise exception 'Isi alasannya.'; end if;
  select * into x from produksi_harian where id = p_id for update;
  if not found or x.batal then raise exception 'Catatan ini sudah dibatalkan.'; end if;
  update produksi_harian set batal = true, alasan_batal = btrim(p_alasan), dibatalkan_oleh = auth.uid() where id = p_id;
  -- kalau freezer sudah dihitung sesudahnya, stok sudah sesuai kenyataan dan tidak perlu dikurangi
  if x.mutasi_id is not null and not exists (select 1 from mutasi_stok where produk_id = x.produk_id and jenis = 'hitung' and id > x.mutasi_id) then
    insert into mutasi_stok(produk_id, jenis, qty, catatan) values (x.produk_id, 'produksi', -x.qty, 'Catatan produksi dibatalkan: ' || btrim(p_alasan));
  end if;
end $$;

-- jalur lama "Produksi" di Stok beku ditutup, supaya semua produksi tercatat di satu tempat
create or replace function catat_stok(p_kunci uuid, p_produk uuid, p_jenis jenis_mutasi, p_qty int, p_catatan text default null) returns int
language plpgsql security definer set search_path = public as $$
declare v_sisa int; v_ubah int;
begin
  if not punya('operasional','produksi','pengelola') then raise exception 'Bagianmu tidak punya izin mencatat stok.' using errcode = '42501'; end if;
  if exists (select 1 from mutasi_stok where kunci = p_kunci) then return (select sisa from stok_beku where produk_id = p_produk); end if;
  if not exists (select 1 from produk where id = p_produk and jenis = 'beku') then raise exception 'Stok hanya dicatat untuk roti beku.'; end if;
  perform 1 from produk where id = p_produk for update;
  select coalesce(sum(qty), 0) into v_sisa from mutasi_stok where produk_id = p_produk;
  if p_jenis = 'produksi' then raise exception 'Produksi sekarang dicatat di tab Produksi. Muat ulang aplikasi.';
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

create trigger produksi_log after insert or update on produksi_harian for each row execute function catat_perubahan();
create trigger produksi_tanpa_hapus before delete on produksi_harian for each row execute function tolak_hapus();
alter table produksi_harian enable row level security;
create policy produksi_baca on produksi_harian for select using (punya('manajemen','operasional','produksi','pengelola'));
revoke all on produksi_harian from anon, authenticated;
grant select on produksi_harian to authenticated;
revoke execute on function catat_produksi(uuid, date, text, jsonb, text, boolean), batal_produksi(bigint, text) from public, anon;
grant execute on function catat_produksi(uuid, date, text, jsonb, text, boolean), batal_produksi(bigint, text) to authenticated;
notify pgrst, 'reload schema';
