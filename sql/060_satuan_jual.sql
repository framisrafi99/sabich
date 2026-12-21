-- 060_satuan_jual.sql : sebagian roti dijual per lembar (bukan per pack)
-- produk.harga_pack = harga per satuan jual; qty di order, stok, dan stok_minimum mengikuti satuan jual produknya.

alter table produk add column satuan_jual text not null default 'pack' check (satuan_jual in ('pack','lembar'));
comment on column produk.harga_pack is 'Harga per satuan jual: per pack, atau per lembar bila satuan_jual = lembar';

-- Gluten Free dan Lavash: di Accurate memang selalu dijual per lembar (Rp3.500 dan Rp6.500)
update produk set satuan_jual = 'lembar', harga_pack = round(harga_pack / isi_per_pack), stok_minimum = stok_minimum * isi_per_pack
where kode in ('004GF','001LB') and satuan_jual = 'pack' and isi_per_pack is not null
  and not exists (select 1 from diskon d where d.produk_id = produk.id and d.harga_khusus is not null);

-- biaya tambahan "per pack" menghitung lembar sebagai pack (dibulatkan ke atas)
create or replace function simpan_pesanan(p_kunci uuid, p_jenis jenis_pesanan, p_pelanggan uuid, p_tgl_kirim date, p_cara_bayar cara_bayar,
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
  for r in select x.produk_id, x.qty, p.jenis, p.aktif, p.nama, p.satuan_jual, p.isi_per_pack
           from jsonb_to_recordset(p_baris) x(produk_id uuid, qty int) left join produk p on p.id = x.produk_id loop
    if r.nama is null then raise exception 'Ada produk yang tidak dikenal.'; end if;
    if not r.aktif then raise exception 'Produk % sudah nonaktif.', r.nama; end if;
    if r.qty is null or r.qty < 1 then raise exception 'Jumlah % harus minimal 1.', r.nama; end if;
    v_total := v_total + r.qty * harga_untuk(p_pelanggan, r.produk_id, p_tgl_kirim);
    v_pack := v_pack + case when r.satuan_jual = 'lembar' then ceil(r.qty::numeric / coalesce(r.isi_per_pack, 1))::int else r.qty end;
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

-- satuan jual tidak boleh diganti dari aplikasi: arti harganya ikut berubah
create or replace function jaga_produk() returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE' and new.harga_pack is distinct from old.harga_pack and not public.jalur_resmi() then
    raise exception 'Harga diubah lewat usulan, lalu disetujui manajemen.';
  end if;
  if tg_op = 'UPDATE' and new.satuan_jual is distinct from old.satuan_jual and not public.jalur_resmi() then
    raise exception 'Satuan jual tidak bisa diganti di sini karena arti harganya ikut berubah. Hubungi pengelola sistem.';
  end if;
  return new;
end $$;
