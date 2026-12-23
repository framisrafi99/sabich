-- 120_jaga_titik.sql : titik pelanggan tidak bisa disimpan dari tempat produksi (radius 300 m)
create or replace function simpan_titik(p_pelanggan uuid, p_lat double precision, p_lng double precision) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not punya('pengirim','operasional','pengelola') then raise exception 'Bagianmu tidak punya izin.' using errcode = '42501'; end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then raise exception 'Titik lokasi tidak sah.'; end if;
  if sqrt(power((p_lat + 8.6545446) * 111, 2) + power((p_lng - 115.204443) * 109.7, 2)) <= 0.3 then raise exception 'Kamu masih di tempat Sabich. Simpan titiknya nanti, saat sudah sampai di tempat pelanggan.'; end if;
  update pelanggan set lat = p_lat, lng = p_lng, titik_dari = null where id = p_pelanggan;
  if not found then raise exception 'Pelanggan tidak ditemukan.'; end if;
end $$;
