-- 050_kwitansi.sql : nomor kwitansi untuk pembayaran tunai dan catatan siapa yang mengirimkannya
insert into penomoran(awalan) values ('KWT');
alter table pembayaran add column nomor text unique, add column kwitansi_pada timestamptz, add column kwitansi_oleh uuid;
create function nomor_kwitansi() returns trigger language plpgsql security definer set search_path = public as $$
begin if new.cara = 'tunai' and new.nomor is null then new.nomor := kode_berikut('KWT'); end if; return new; end $$;
create trigger pembayaran_nomor before insert on pembayaran for each row execute function nomor_kwitansi();
create function tandai_kwitansi(p_id uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  if not punya('operasional','pengelola') then raise exception 'Kwitansi hanya boleh dikirim oleh operasional.' using errcode = '42501'; end if;
  update pembayaran set kwitansi_pada = coalesce(kwitansi_pada, now()), kwitansi_oleh = coalesce(kwitansi_oleh, auth.uid()) where id = p_id and cara = 'tunai' and not batal;
  if not found then raise exception 'Kwitansi hanya untuk pembayaran tunai yang masih berlaku.'; end if;
end $$;
revoke execute on function tandai_kwitansi(uuid), nomor_kwitansi() from public, anon;
grant execute on function tandai_kwitansi(uuid) to authenticated;
