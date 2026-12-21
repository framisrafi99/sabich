-- 040_pembayaran.sql : catatan pembayaran (tunai, transfer, cicilan), cek transfer, setoran dari pembayaran, pelanggan oleh pengirim

create table pembayaran (
  id uuid primary key default gen_random_uuid(),
  kunci uuid unique not null,
  pesanan_id uuid not null references pesanan(id),
  jumlah numeric not null check (jumlah > 0),
  cara cara_bayar not null check (cara in ('tunai','transfer')),
  dicek boolean not null default false,
  batal boolean not null default false,
  alasan_batal text,
  setoran_id uuid references setoran(id),
  catatan text,
  oleh uuid default auth.uid(),
  waktu timestamptz not null default now()
);
create index bayar_pesanan on pembayaran (pesanan_id);
alter table pesanan add column dibayar numeric not null default 0 check (dibayar >= 0);
update pesanan set dibayar = total where lunas;
create function isi_dibayar() returns trigger language plpgsql as $$
begin if new.jenis = 'langsung' then new.dibayar := new.total; end if; return new; end $$;
create trigger pesanan_isi_dibayar before insert on pesanan for each row execute function isi_dibayar();

create function _bayar(p_kunci uuid, p_pesanan uuid, p_jumlah numeric, p_cara cara_bayar, p_catatan text) returns uuid
language plpgsql security definer set search_path = public as $$
declare o pesanan; v uuid;
begin
  select id into v from pembayaran where kunci = p_kunci; if found then return v; end if;
  select * into o from pesanan where id = p_pesanan for update;
  if not found or o.status = 'batal' then raise exception 'Order tidak ditemukan atau sudah dibatalkan.'; end if;
  if p_cara is null or p_cara not in ('tunai','transfer') then raise exception 'Pilih tunai atau transfer.'; end if;
  if p_jumlah is null or p_jumlah <= 0 then raise exception 'Jumlah pembayaran harus lebih dari 0.'; end if;
  if p_jumlah > o.total - o.dibayar then raise exception 'Jumlahnya melebihi sisa tagihan (Rp%).', (o.total - o.dibayar)::bigint; end if;
  insert into pembayaran(kunci, pesanan_id, jumlah, cara, dicek, catatan)
  values (p_kunci, p_pesanan, p_jumlah, p_cara, p_cara = 'transfer' and punya('operasional','pengelola'), nullif(btrim(p_catatan), '')) returning id into v;
  update pesanan set dibayar = dibayar + p_jumlah, lunas = (dibayar + p_jumlah >= total), lunas_pada = case when dibayar + p_jumlah >= total then now() end where id = p_pesanan;
  return v;
end $$;

create function catat_bayar(p_kunci uuid, p_pesanan uuid, p_jumlah numeric, p_cara cara_bayar, p_catatan text default null) returns uuid
language plpgsql security definer set search_path = public as $$
begin
  if not punya('pengirim','operasional','pengelola') then raise exception 'Bagianmu tidak punya izin mencatat pembayaran.' using errcode = '42501'; end if;
  return _bayar(p_kunci, p_pesanan, p_jumlah, p_cara, p_catatan);
end $$;

create function periksa_bayar(p_id uuid, p_terima boolean, p_alasan text default null) returns void
language plpgsql security definer set search_path = public as $$
declare b pembayaran;
begin
  if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin.' using errcode = '42501'; end if;
  select * into b from pembayaran where id = p_id for update;
  if not found or b.batal then raise exception 'Pembayaran tidak ditemukan atau sudah dibatalkan.'; end if;
  if p_terima then
    if b.cara <> 'transfer' or b.dicek then raise exception 'Pembayaran ini tidak perlu dicek lagi.'; end if;
    update pembayaran set dicek = true where id = p_id;
  else
    if b.setoran_id is not null then raise exception 'Uangnya sudah masuk setoran, jadi tidak bisa dibatalkan.'; end if;
    if nullif(btrim(p_alasan), '') is null then raise exception 'Alasan wajib diisi.'; end if;
    update pembayaran set batal = true, alasan_batal = btrim(p_alasan) where id = p_id;
    update pesanan set dibayar = dibayar - b.jumlah, lunas = false, lunas_pada = null where id = b.pesanan_id;
  end if;
end $$;

drop function selesai_kirim(uuid, jsonb, text, numeric, text);
create function selesai_kirim(p_id uuid, p_terima jsonb, p_foto text, p_bayar numeric default 0, p_cara cara_bayar default null, p_catatan text default null, p_kunci uuid default null) returns void
language plpgsql security definer set search_path = public as $$
declare o pesanan; r record; v_total numeric := 0; v_ada int := 0; v_t int; v_biaya numeric;
begin
  if not punya('pengirim','operasional','pengelola') then raise exception 'Bagianmu tidak punya izin mengantar order.' using errcode = '42501'; end if;
  if nullif(btrim(p_foto), '') is null then raise exception 'Foto bukti wajib ada.'; end if;
  select * into o from pesanan where id = p_id for update;
  if not found or o.status <> 'baru' or o.jenis <> 'kiriman' then raise exception 'Order ini sudah diproses.'; end if;
  for r in select b.id, b.produk_id, b.qty, b.harga_pack, p.jenis, p.nama,
                  (select (x.qty)::int from jsonb_to_recordset(coalesce(p_terima, '[]'::jsonb)) x(produk_id uuid, qty int) where x.produk_id = b.produk_id limit 1) as t
           from pesanan_baris b join produk p on p.id = b.produk_id where b.pesanan_id = p_id loop
    v_t := coalesce(r.t, r.qty);
    if v_t < 0 or v_t > r.qty then raise exception 'Jumlah diterima % harus antara 0 dan %.', r.nama, r.qty; end if;
    update pesanan_baris set qty_terima = v_t where id = r.id;
    v_total := v_total + v_t * r.harga_pack; v_ada := v_ada + v_t;
    if r.jenis = 'beku' then
      if v_t > 0 then insert into mutasi_stok(produk_id, jenis, qty, pesanan_id) values (r.produk_id, 'jual', -v_t, p_id); end if;
      if r.qty - v_t > 0 then insert into mutasi_stok(produk_id, jenis, qty, pesanan_id, catatan) values (r.produk_id, 'terbuang', -(r.qty - v_t), p_id, 'Dikembalikan pelanggan, ' || o.nomor); end if;
    end if;
  end loop;
  v_biaya := case when v_ada = 0 then 0 else o.biaya_tambahan end;
  update pesanan set status = 'terkirim', foto_bukti = btrim(p_foto), dikirim_oleh = auth.uid(), dikirim_pada = now(), biaya_tambahan = v_biaya, total = v_total + v_biaya,
    lunas = (v_total + v_biaya <= dibayar), jatuh_tempo = coalesce(jatuh_tempo, tgl_kirim + (select c.tempo_hari from pelanggan c where c.id = o.pelanggan_id)),
    catatan = nullif(btrim(concat_ws(' | ', catatan, nullif(btrim(p_catatan), ''))), '')
  where id = p_id;
  if coalesce(p_bayar, 0) > 0 then perform _bayar(coalesce(p_kunci, gen_random_uuid()), p_id, p_bayar, p_cara, null); end if;
end $$;

create or replace function ubah_status_pesanan(p_id uuid, p_aksi text, p_alasan text default null) returns void
language plpgsql security definer set search_path = public as $$
declare o pesanan;
begin
  if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin.' using errcode = '42501'; end if;
  if p_aksi = 'terkirim' then
    update pesanan set status = 'terkirim', dikirim_oleh = auth.uid(), dikirim_pada = now(), lunas = (total <= dibayar),
      jatuh_tempo = coalesce(jatuh_tempo, tgl_kirim + (select c.tempo_hari from pelanggan c where c.id = pesanan.pelanggan_id))
    where id = p_id and status = 'baru' returning * into o;
    if not found then raise exception 'Order ini sudah diproses.'; end if;
    update pesanan_baris set qty_terima = qty where pesanan_id = p_id;
    insert into mutasi_stok(produk_id, jenis, qty, pesanan_id)
    select b.produk_id, 'jual', -b.qty, p_id from pesanan_baris b join produk p on p.id = b.produk_id where b.pesanan_id = p_id and p.jenis = 'beku';
  elsif p_aksi = 'batal' then
    if nullif(btrim(p_alasan), '') is null then raise exception 'Alasan pembatalan wajib diisi.'; end if;
    select * into o from pesanan where id = p_id for update;
    if not found or o.status = 'batal' then raise exception 'Order ini sudah dibatalkan.'; end if;
    if exists (select 1 from pembayaran where pesanan_id = p_id and not batal) then raise exception 'Order ini sudah ada pembayarannya. Batalkan pembayarannya dulu.'; end if;
    update pesanan set status = 'batal', lunas = false, lunas_pada = null, dibayar = 0, alasan_batal = btrim(p_alasan) where id = p_id;
    if o.status = 'terkirim' then
      insert into mutasi_stok(produk_id, jenis, qty, pesanan_id, catatan)
      select m.produk_id, m.jenis, -m.qty, p_id, 'Pembatalan ' || o.nomor from mutasi_stok m where m.pesanan_id = p_id;
    end if;
  else raise exception 'Aksi tidak dikenal.';
  end if;
end $$;

create or replace function terima_setoran(p_kunci uuid, p_tgl date, p_diterima numeric, p_catatan text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_harus numeric; v_n int;
begin
  if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin menerima setoran.' using errcode = '42501'; end if;
  select id into v_id from setoran where kunci = p_kunci; if found then return v_id; end if;
  if p_diterima is null or p_diterima < 0 then raise exception 'Isi jumlah uang yang diterima.'; end if;
  perform 1 from pembayaran where cara = 'tunai' and not batal and setoran_id is null and (waktu at time zone 'Asia/Makassar')::date = p_tgl for update;
  select count(*), coalesce(sum(jumlah), 0) into v_n, v_harus from pembayaran where cara = 'tunai' and not batal and setoran_id is null and (waktu at time zone 'Asia/Makassar')::date = p_tgl;
  if v_n = 0 then raise exception 'Tidak ada uang tunai yang belum disetor untuk tanggal itu.'; end if;
  if p_diterima <> v_harus and nullif(btrim(p_catatan), '') is null then raise exception 'Jumlahnya berbeda dari yang seharusnya. Isi catatan penjelasannya.'; end if;
  insert into setoran(kunci, tgl, seharusnya, dilaporkan, diterima, catatan) values (p_kunci, p_tgl, v_harus, v_harus, p_diterima, nullif(btrim(p_catatan), '')) returning id into v_id;
  update pembayaran set setoran_id = v_id, dicek = true where cara = 'tunai' and not batal and setoran_id is null and (waktu at time zone 'Asia/Makassar')::date = p_tgl;
  return v_id;
end $$;

create function simpan_pelanggan_lapangan(p_id uuid, p_nama text, p_alamat text, p_area text, p_hp text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if not punya('pengirim','operasional','pengelola') then raise exception 'Bagianmu tidak punya izin.' using errcode = '42501'; end if;
  if nullif(btrim(p_nama), '') is null or nullif(btrim(p_alamat), '') is null or nullif(btrim(p_hp), '') is null then raise exception 'Nama, alamat, dan nomor HP wajib diisi.'; end if;
  begin
    if p_id is null then
      insert into pelanggan(nama, alamat, area, hp) values (btrim(p_nama), btrim(p_alamat), nullif(btrim(p_area), ''), btrim(p_hp)) returning id into v;
    else
      update pelanggan set nama = btrim(p_nama), alamat = btrim(p_alamat), area = nullif(btrim(p_area), ''), hp = btrim(p_hp) where id = p_id and kode <> 'UMUM' returning id into v;
      if v is null then raise exception 'Pelanggan tidak ditemukan.'; end if;
    end if;
  exception when unique_violation then raise exception 'Sudah ada pelanggan dengan nama itu (atau sangat mirip).';
            when check_violation then raise exception 'Alamat dan nomor HP (minimal 9 angka) wajib diisi dengan benar.';
  end;
  return v;
end $$;

create trigger pembayaran_log after insert or update on pembayaran for each row execute function catat_perubahan();
create trigger pembayaran_tanpa_hapus before delete on pembayaran for each row execute function tolak_hapus();
alter table pembayaran enable row level security;
create policy bayar_baca on pembayaran for select using (punya('manajemen','operasional','pengirim','pengelola'));
revoke all on pembayaran from anon;
revoke insert, update, delete, truncate on pembayaran from authenticated;
grant select on pembayaran to authenticated;
revoke execute on function _bayar(uuid, uuid, numeric, cara_bayar, text) from public, anon, authenticated;
revoke execute on function catat_bayar(uuid, uuid, numeric, cara_bayar, text), periksa_bayar(uuid, boolean, text), selesai_kirim(uuid, jsonb, text, numeric, cara_bayar, text, uuid), simpan_pelanggan_lapangan(uuid, text, text, text, text) from public, anon;
grant execute on function catat_bayar(uuid, uuid, numeric, cara_bayar, text), periksa_bayar(uuid, boolean, text), selesai_kirim(uuid, jsonb, text, numeric, cara_bayar, text, uuid), simpan_pelanggan_lapangan(uuid, text, text, text, text) to authenticated;
