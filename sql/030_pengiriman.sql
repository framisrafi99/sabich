-- 030_pengiriman.sql : antar order (foto bukti, jumlah diterima), titik lokasi, setoran tunai

alter table pesanan add column foto_bukti text, add column tunai_diterima numeric check (tunai_diterima >= 0),
  add column dikirim_oleh uuid, add column dikirim_pada timestamptz, add column setoran_id uuid;
alter table pesanan_baris add column qty_terima int check (qty_terima >= 0 and qty_terima <= qty);

create table setoran (
  id          uuid primary key default gen_random_uuid(),
  kunci       uuid unique not null,
  tgl         date not null,
  seharusnya  numeric not null,
  dilaporkan  numeric not null,
  diterima    numeric not null check (diterima >= 0),
  selisih     numeric generated always as (diterima - seharusnya) stored,
  catatan     text,
  oleh        uuid default auth.uid(),
  waktu       timestamptz not null default now()
);
alter table pesanan add constraint pesanan_setoran_fk foreign key (setoran_id) references setoran(id);

-- ---------- selesai antar ----------
create function selesai_kirim(p_id uuid, p_terima jsonb, p_foto text, p_tunai numeric default null, p_catatan text default null) returns void
language plpgsql security definer set search_path = public as $$
declare o pesanan; r record; v_total numeric := 0; v_ada int := 0; v_t int;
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
  if o.cara_bayar = 'tunai' then
    if p_tunai is null or p_tunai < 0 then raise exception 'Isi jumlah uang tunai yang diterima.'; end if;
  else p_tunai := null;
  end if;
  update pesanan set status = 'terkirim', foto_bukti = btrim(p_foto), tunai_diterima = p_tunai, dikirim_oleh = auth.uid(), dikirim_pada = now(),
    biaya_tambahan = case when v_ada = 0 then 0 else biaya_tambahan end,
    total = v_total + case when v_ada = 0 then 0 else biaya_tambahan end,
    catatan = nullif(btrim(concat_ws(' | ', catatan, nullif(btrim(p_catatan), ''))), '')
  where id = p_id;
end $$;

-- tanpa foto hanya boleh operasional/pengelola (cadangan bila HP pengirim bermasalah)
create or replace function ubah_status_pesanan(p_id uuid, p_aksi text, p_alasan text default null) returns void
language plpgsql security definer set search_path = public as $$
declare o pesanan;
begin
  if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin.' using errcode = '42501'; end if;
  if p_aksi = 'terkirim' then
    update pesanan set status = 'terkirim', dikirim_oleh = auth.uid(), dikirim_pada = now() where id = p_id and status = 'baru' returning * into o;
    if not found then raise exception 'Order ini sudah diproses.'; end if;
    update pesanan_baris set qty_terima = qty where pesanan_id = p_id;
    insert into mutasi_stok(produk_id, jenis, qty, pesanan_id)
    select b.produk_id, 'jual', -b.qty, p_id from pesanan_baris b join produk p on p.id = b.produk_id where b.pesanan_id = p_id and p.jenis = 'beku';
  elsif p_aksi = 'lunas' then
    update pesanan set lunas = true, lunas_pada = now() where id = p_id and status <> 'batal' and not lunas;
    if not found then raise exception 'Order ini sudah lunas atau sudah dibatalkan.'; end if;
  elsif p_aksi = 'batal' then
    if nullif(btrim(p_alasan), '') is null then raise exception 'Alasan pembatalan wajib diisi.'; end if;
    select * into o from pesanan where id = p_id for update;
    if not found or o.status = 'batal' then raise exception 'Order ini sudah dibatalkan.'; end if;
    if o.setoran_id is not null then raise exception 'Uang order ini sudah masuk setoran, jadi tidak bisa dibatalkan.'; end if;
    update pesanan set status = 'batal', lunas = false, lunas_pada = null, alasan_batal = btrim(p_alasan) where id = p_id;
    if o.status = 'terkirim' then
      insert into mutasi_stok(produk_id, jenis, qty, pesanan_id, catatan)
      select m.produk_id, m.jenis, -m.qty, p_id, 'Pembatalan ' || o.nomor from mutasi_stok m where m.pesanan_id = p_id;
    end if;
  else raise exception 'Aksi tidak dikenal.';
  end if;
end $$;

-- ---------- titik lokasi pelanggan ----------
create function simpan_titik(p_pelanggan uuid, p_lat double precision, p_lng double precision) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not punya('pengirim','operasional','pengelola') then raise exception 'Bagianmu tidak punya izin.' using errcode = '42501'; end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then raise exception 'Titik lokasi tidak sah.'; end if;
  update pelanggan set lat = p_lat, lng = p_lng where id = p_pelanggan;
  if not found then raise exception 'Pelanggan tidak ditemukan.'; end if;
end $$;

-- ---------- setoran tunai dari pengirim ----------
create function terima_setoran(p_kunci uuid, p_tgl date, p_diterima numeric, p_catatan text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_harus numeric; v_lapor numeric; v_n int;
begin
  if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin menerima setoran.' using errcode = '42501'; end if;
  select id into v_id from setoran where kunci = p_kunci; if found then return v_id; end if;
  if p_diterima is null or p_diterima < 0 then raise exception 'Isi jumlah uang yang diterima.'; end if;
  perform 1 from pesanan where jenis = 'kiriman' and tgl_kirim = p_tgl and status = 'terkirim' and cara_bayar = 'tunai' and setoran_id is null for update;
  select count(*), coalesce(sum(total), 0), coalesce(sum(tunai_diterima), 0) into v_n, v_harus, v_lapor
  from pesanan where jenis = 'kiriman' and tgl_kirim = p_tgl and status = 'terkirim' and cara_bayar = 'tunai' and setoran_id is null;
  if v_n = 0 then raise exception 'Tidak ada uang tunai yang belum disetor untuk tanggal itu.'; end if;
  if p_diterima <> v_harus and nullif(btrim(p_catatan), '') is null then raise exception 'Jumlahnya berbeda dari yang seharusnya. Isi catatan penjelasannya.'; end if;
  insert into setoran(kunci, tgl, seharusnya, dilaporkan, diterima, catatan) values (p_kunci, p_tgl, v_harus, v_lapor, p_diterima, nullif(btrim(p_catatan), '')) returning id into v_id;
  update pesanan set setoran_id = v_id, lunas = true, lunas_pada = now()
  where jenis = 'kiriman' and tgl_kirim = p_tgl and status = 'terkirim' and cara_bayar = 'tunai' and setoran_id is null;
  return v_id;
end $$;

create trigger setoran_log after insert on setoran for each row execute function catat_perubahan();
create trigger setoran_kunci before delete or update on setoran for each row execute function tolak_hapus();
alter table setoran enable row level security;
create policy setoran_baca on setoran for select using (punya('manajemen','operasional','pengirim','pengelola'));
revoke all on setoran from anon;
revoke insert, update, delete, truncate on setoran from authenticated;
grant select on setoran to authenticated;
revoke execute on function selesai_kirim(uuid, jsonb, text, numeric, text), simpan_titik(uuid, double precision, double precision), terima_setoran(uuid, date, numeric, text) from public, anon;
grant execute on function selesai_kirim(uuid, jsonb, text, numeric, text), simpan_titik(uuid, double precision, double precision), terima_setoran(uuid, date, numeric, text) to authenticated;
