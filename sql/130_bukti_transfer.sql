-- 130_bukti_transfer.sql : transfer wajib disertai foto bukti, dan baru dihitung lunas setelah kantor memastikan uangnya masuk
-- pesanan.dibayar  = uang yang sudah pasti (tunai, atau transfer yang sudah dicek kantor)
-- pesanan.menunggu = transfer yang sudah dicatat tetapi belum dicek kantor
alter table pembayaran add column bukti text, add column bukti_oleh uuid, add column bukti_pada timestamptz;
alter table pesanan add column menunggu numeric not null default 0 check (menunggu >= 0);

drop function _bayar(uuid, uuid, numeric, cara_bayar, text);
drop function catat_bayar(uuid, uuid, numeric, cara_bayar, text);
drop function selesai_kirim(uuid, jsonb, text, numeric, cara_bayar, text, uuid);
drop function selesai_scan(text, text, uuid, double precision, double precision, text);

create function _bayar(p_kunci uuid, p_pesanan uuid, p_jumlah numeric, p_cara cara_bayar, p_catatan text, p_bukti text) returns uuid
language plpgsql security definer set search_path = public as $$
declare o pesanan; v uuid; v_pasti boolean; v_sisa numeric; v_bukti text := nullif(btrim(p_bukti), '');
begin
  select id into v from pembayaran where kunci = p_kunci; if found then return v; end if;
  select * into o from pesanan where id = p_pesanan for update;
  if not found or o.status = 'batal' then raise exception 'Order tidak ditemukan atau sudah dibatalkan.'; end if;
  if p_cara is null or p_cara not in ('tunai','transfer') then raise exception 'Pilih tunai atau transfer.'; end if;
  if p_cara = 'transfer' and v_bukti is null then raise exception 'Foto bukti transfer wajib ada. Kalau belum ada buktinya, pilih dibayar nanti. Kalau tempat unggahnya tidak terlihat, muat ulang aplikasi.'; end if;
  if p_jumlah is null or p_jumlah <= 0 then raise exception 'Jumlah pembayaran harus lebih dari 0.'; end if;
  v_sisa := o.total - o.dibayar - o.menunggu;
  if p_jumlah > v_sisa then
    if o.menunggu > 0 then raise exception 'Jumlahnya melebihi sisa tagihan (Rp%). Ada transfer Rp% yang masih menunggu dicek.', greatest(v_sisa, 0)::bigint, o.menunggu::bigint; end if;
    raise exception 'Jumlahnya melebihi sisa tagihan (Rp%).', greatest(v_sisa, 0)::bigint;
  end if;
  v_pasti := p_cara = 'tunai' or punya('operasional','pengelola');
  insert into pembayaran(kunci, pesanan_id, jumlah, cara, dicek, catatan, bukti, bukti_oleh, bukti_pada)
  values (p_kunci, p_pesanan, p_jumlah, p_cara, p_cara = 'transfer' and v_pasti, nullif(btrim(p_catatan), ''),
    case when p_cara = 'transfer' then v_bukti end, case when p_cara = 'transfer' then auth.uid() end, case when p_cara = 'transfer' then now() end) returning id into v;
  if v_pasti then
    update pesanan set dibayar = dibayar + p_jumlah, lunas = (dibayar + p_jumlah >= total), lunas_pada = case when dibayar + p_jumlah >= total then now() end where id = p_pesanan;
  else
    update pesanan set menunggu = menunggu + p_jumlah where id = p_pesanan;
  end if;
  return v;
end $$;

create function catat_bayar(p_kunci uuid, p_pesanan uuid, p_jumlah numeric, p_cara cara_bayar, p_catatan text default null, p_bukti text default null) returns uuid
language plpgsql security definer set search_path = public as $$
begin
  if not punya('pengirim','operasional','pengelola') then raise exception 'Bagianmu tidak punya izin mencatat pembayaran.' using errcode = '42501'; end if;
  return _bayar(p_kunci, p_pesanan, p_jumlah, p_cara, p_catatan, p_bukti);
end $$;

create or replace function periksa_bayar(p_id uuid, p_terima boolean, p_alasan text default null) returns void
language plpgsql security definer set search_path = public as $$
declare b pembayaran;
begin
  if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin.' using errcode = '42501'; end if;
  select * into b from pembayaran where id = p_id for update;
  if not found or b.batal then raise exception 'Pembayaran tidak ditemukan atau sudah dibatalkan.'; end if;
  if p_terima then
    if b.cara <> 'transfer' or b.dicek then raise exception 'Pembayaran ini tidak perlu dicek lagi.'; end if;
    update pembayaran set dicek = true where id = p_id;
    update pesanan set menunggu = menunggu - b.jumlah, dibayar = dibayar + b.jumlah, lunas = (dibayar + b.jumlah >= total),
      lunas_pada = case when dibayar + b.jumlah >= total then now() end where id = b.pesanan_id;
  else
    if b.setoran_id is not null then raise exception 'Uangnya sudah masuk setoran, jadi tidak bisa dibatalkan.'; end if;
    if nullif(btrim(p_alasan), '') is null then raise exception 'Alasan wajib diisi.'; end if;
    update pembayaran set batal = true, alasan_batal = btrim(p_alasan) where id = p_id;
    if b.cara = 'transfer' and not b.dicek then update pesanan set menunggu = menunggu - b.jumlah where id = b.pesanan_id;
    else update pesanan set dibayar = dibayar - b.jumlah, lunas = false, lunas_pada = null where id = b.pesanan_id; end if;
  end if;
end $$;

-- bukti menyusul, atau diganti karena fotonya tidak jelas (hanya selama belum dicek kantor)
create function unggah_bukti(p_id uuid, p_bukti text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not punya('pengirim','operasional','pengelola') then raise exception 'Bagianmu tidak punya izin mengunggah bukti transfer.' using errcode = '42501'; end if;
  if nullif(btrim(p_bukti), '') is null then raise exception 'Pilih foto bukti transfernya dulu.'; end if;
  update pembayaran set bukti = btrim(p_bukti), bukti_oleh = auth.uid(), bukti_pada = now() where id = p_id and cara = 'transfer' and not batal and not dicek;
  if not found then raise exception 'Transfer ini sudah dicek atau dibatalkan.'; end if;
end $$;

create or replace function selesai_kirim(p_id uuid, p_terima jsonb, p_foto text, p_bayar numeric default 0, p_cara cara_bayar default null, p_catatan text default null, p_kunci uuid default null, p_bukti text default null) returns void
language plpgsql security definer set search_path = public as $$
declare o pesanan; r record; v_total numeric := 0; v_ada int := 0; v_t int; v_biaya numeric;
begin
  if not punya('pengirim','operasional','pengelola') then raise exception 'Bagianmu tidak punya izin mengantar order.' using errcode = '42501'; end if;
  if nullif(btrim(p_foto), '') is null and coalesce(current_setting('app.scan', true), '') <> '1' then raise exception 'Foto bukti wajib ada.'; end if;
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
  update pesanan set status = 'terkirim', foto_bukti = nullif(btrim(p_foto), ''), dikirim_oleh = auth.uid(), dikirim_pada = now(), biaya_tambahan = v_biaya, total = v_total + v_biaya,
    lunas = (v_total + v_biaya <= dibayar), jatuh_tempo = coalesce(jatuh_tempo, tgl_kirim + (select c.tempo_hari from pelanggan c where c.id = o.pelanggan_id)),
    catatan = nullif(btrim(concat_ws(' | ', catatan, nullif(btrim(p_catatan), ''))), '')
  where id = p_id;
  if coalesce(p_bayar, 0) > 0 then perform _bayar(coalesce(p_kunci, gen_random_uuid()), p_id, p_bayar, p_cara, null, p_bukti); end if;
end $$;

create or replace function selesai_scan(p_nomor text, p_cara text, p_kunci uuid, p_lat double precision default null, p_lng double precision default null, p_foto text default null, p_bukti text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o pesanan; v_sisa numeric; v_sudah boolean := false;
begin
  if not punya('pengirim','operasional','pengelola') then raise exception 'Bagianmu tidak punya izin mengantar order.' using errcode = '42501'; end if;
  if p_cara is null or p_cara not in ('tunai','transfer','nanti') then raise exception 'Pilih cara bayarnya dulu.'; end if;
  if p_kunci is null then raise exception 'Kunci pencatatan kosong. Muat ulang halaman.'; end if;
  select * into o from pesanan where nomor = p_nomor and jenis = 'kiriman' and not saldo_awal for update;
  if not found then raise exception 'Struk % tidak ditemukan.', p_nomor; end if;
  if o.status = 'batal' then raise exception 'Order % sudah dibatalkan.', p_nomor; end if;
  if o.status = 'terkirim' then v_sudah := true;
  else
    v_sisa := greatest(o.total - o.dibayar - o.menunggu, 0);
    perform set_config('app.scan', '1', true);
    perform selesai_kirim(o.id, null, p_foto, case when p_cara = 'nanti' then 0 else v_sisa end, case when p_cara = 'nanti' then null else p_cara::cara_bayar end, null, p_kunci, p_bukti);
    perform set_config('app.scan', '', true);
    update pesanan set scan_pada = now(), scan_lat = p_lat, scan_lng = p_lng where id = o.id;
  end if;
  select * into o from pesanan where id = o.id;
  return jsonb_build_object('sudah', v_sudah, 'nomor', o.nomor, 'total', o.total, 'dibayar', o.dibayar, 'lunas', o.lunas, 'menunggu', o.menunggu,
    'cara', (select string_agg(distinct b.cara::text, ', ') from pembayaran b where b.pesanan_id = o.id and not b.batal));
end $$;

create or replace function batal_antar(p_id uuid, p_alasan text) returns void
language plpgsql security definer set search_path = public as $$
declare o pesanan;
begin
  if not punya('operasional','pengelola') then raise exception 'Hanya kantor yang bisa membatalkan hasil antar.' using errcode = '42501'; end if;
  if nullif(btrim(p_alasan), '') is null then raise exception 'Alasan wajib diisi.'; end if;
  select * into o from pesanan where id = p_id for update;
  if not found or o.jenis <> 'kiriman' or o.saldo_awal or o.status <> 'terkirim' then raise exception 'Kiriman ini belum selesai diantar, atau tidak bisa dikembalikan.'; end if;
  if exists (select 1 from pembayaran where pesanan_id = p_id and not batal and setoran_id is not null) then raise exception 'Uang tunainya sudah masuk setoran, jadi hasil antar tidak bisa dibatalkan.'; end if;
  if exists (select 1 from pembayaran where pesanan_id = p_id and not batal and cara = 'transfer' and dicek) then raise exception 'Transfernya sudah dicek masuk, jadi hasil antar tidak bisa dibatalkan.'; end if;
  if exists (select 1 from pembayaran where pesanan_id = p_id and not batal and kwitansi_pada is not null) then raise exception 'Kwitansinya sudah dikirim ke pelanggan, jadi hasil antar tidak bisa dibatalkan.'; end if;
  update pembayaran set batal = true, alasan_batal = 'Hasil antar dibatalkan: ' || btrim(p_alasan) where pesanan_id = p_id and not batal;
  insert into mutasi_stok(produk_id, jenis, qty, pesanan_id, catatan)
  select produk_id, jenis, -sum(qty), p_id, 'Hasil antar dibatalkan, ' || o.nomor from mutasi_stok where pesanan_id = p_id group by produk_id, jenis having sum(qty) <> 0;
  update pesanan_baris set qty_terima = null where pesanan_id = p_id;
  update pesanan set status = 'baru', dibayar = 0, menunggu = 0, lunas = false, lunas_pada = null, foto_bukti = null, dikirim_oleh = null, dikirim_pada = null, scan_pada = null, scan_lat = null, scan_lng = null,
    jatuh_tempo = case when cara_bayar = 'ditagih' then jatuh_tempo end, alasan_ulang = btrim(p_alasan),
    total = (select sum(b.qty * b.harga_pack) from pesanan_baris b where b.pesanan_id = p_id) + biaya_tambahan
  where id = p_id;
end $$;

revoke execute on function _bayar(uuid, uuid, numeric, cara_bayar, text, text) from public, anon, authenticated;
revoke execute on function catat_bayar(uuid, uuid, numeric, cara_bayar, text, text), unggah_bukti(uuid, text), selesai_kirim(uuid, jsonb, text, numeric, cara_bayar, text, uuid, text), selesai_scan(text, text, uuid, double precision, double precision, text, text) from public, anon;
grant execute on function catat_bayar(uuid, uuid, numeric, cara_bayar, text, text), unggah_bukti(uuid, text), selesai_kirim(uuid, jsonb, text, numeric, cara_bayar, text, uuid, text), selesai_scan(text, text, uuid, double precision, double precision, text, text) to authenticated;

-- transfer yang belum dicek dipindahkan dari "sudah dibayar" ke "menunggu dicek"
update pesanan o set dibayar = o.dibayar - x.j, menunggu = x.j, lunas = (o.dibayar - x.j >= o.total), lunas_pada = case when o.dibayar - x.j >= o.total then o.lunas_pada end
from (select pesanan_id, sum(jumlah) j from pembayaran where cara = 'transfer' and not batal and not dicek group by 1) x where x.pesanan_id = o.id;
notify pgrst, 'reload schema';
