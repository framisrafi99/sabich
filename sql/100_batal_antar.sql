-- 100_batal_antar.sql : mengembalikan kiriman yang salah dicatat selesai menjadi belum diantar (hanya kantor)
alter table pesanan add column alasan_ulang text;
create function batal_antar(p_id uuid, p_alasan text) returns void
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
  update pesanan set status = 'baru', dibayar = 0, lunas = false, lunas_pada = null, foto_bukti = null, dikirim_oleh = null, dikirim_pada = null, scan_pada = null, scan_lat = null, scan_lng = null,
    jatuh_tempo = case when cara_bayar = 'ditagih' then jatuh_tempo end, alasan_ulang = btrim(p_alasan),
    total = (select sum(b.qty * b.harga_pack) from pesanan_baris b where b.pesanan_id = p_id) + biaya_tambahan
  where id = p_id;
end $$;
revoke execute on function batal_antar(uuid, text) from public, anon;
grant execute on function batal_antar(uuid, text) to authenticated;
