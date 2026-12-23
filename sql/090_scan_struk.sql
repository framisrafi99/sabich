-- 090_scan_struk.sql : selesai antar dengan memindai kode QR di struk kiriman
-- Foto tidak wajib di jalur ini; gantinya waktu dan lokasi pemindaian dicatat.
alter table pesanan add column scan_pada timestamptz, add column scan_lat double precision, add column scan_lng double precision;

create or replace function selesai_kirim(p_id uuid, p_terima jsonb, p_foto text, p_bayar numeric default 0, p_cara cara_bayar default null, p_catatan text default null, p_kunci uuid default null) returns void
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
  if coalesce(p_bayar, 0) > 0 then perform _bayar(coalesce(p_kunci, gen_random_uuid()), p_id, p_bayar, p_cara, null); end if;
end $$;

create function selesai_scan(p_nomor text, p_cara text, p_kunci uuid, p_lat double precision default null, p_lng double precision default null, p_foto text default null) returns jsonb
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
    v_sisa := greatest(o.total - o.dibayar, 0);
    perform set_config('app.scan', '1', true);
    perform selesai_kirim(o.id, null, p_foto, case when p_cara = 'nanti' then 0 else v_sisa end, case when p_cara = 'nanti' then null else p_cara::cara_bayar end, null, p_kunci);
    perform set_config('app.scan', '', true);
    update pesanan set scan_pada = now(), scan_lat = p_lat, scan_lng = p_lng where id = o.id;
  end if;
  select * into o from pesanan where id = o.id;
  return jsonb_build_object('sudah', v_sudah, 'nomor', o.nomor, 'total', o.total, 'dibayar', o.dibayar, 'lunas', o.lunas,
    'cara', (select string_agg(distinct b.cara::text, ', ') from pembayaran b where b.pesanan_id = o.id and not b.batal));
end $$;
revoke execute on function selesai_scan(text, text, uuid, double precision, double precision, text) from public, anon;
grant execute on function selesai_scan(text, text, uuid, double precision, double precision, text) to authenticated;
