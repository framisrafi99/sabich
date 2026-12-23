-- 110_titik_otomatis.sql : pelanggan yang belum punya titik lokasi mendapat titik dari tempat struknya discan
alter table pelanggan add column titik_dari uuid references pesanan(id);
create function titik_dari_scan() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.scan_pada is not null and old.scan_pada is null and new.scan_lat is not null and new.scan_lng is not null
     -- bukan di tempat produksi (radius 300 m), karena itu berarti discan sebelum berangkat
     and sqrt(power((new.scan_lat + 8.6545446) * 111, 2) + power((new.scan_lng - 115.204443) * 109.7, 2)) > 0.3 then
    update pelanggan set lat = new.scan_lat, lng = new.scan_lng, titik_dari = new.id where id = new.pelanggan_id and lat is null;
  elsif new.scan_pada is null and old.scan_pada is not null then
    update pelanggan set lat = null, lng = null, titik_dari = null where id = new.pelanggan_id and titik_dari = new.id and lat = old.scan_lat and lng = old.scan_lng;
  end if;
  return null;
end $$;
create trigger pesanan_titik after update on pesanan for each row execute function titik_dari_scan();
revoke execute on function titik_dari_scan() from public, anon, authenticated;
