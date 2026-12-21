-- 031_foto_bukti.sql : tempat simpan foto bukti antar (tertutup, hanya staf)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('bukti', 'bukti', false, 2097152, array['image/jpeg']) on conflict (id) do nothing;
create policy bukti_unggah on storage.objects for insert to authenticated
  with check (bucket_id = 'bukti' and public.punya('pengirim','operasional','pengelola'));
create policy bukti_lihat on storage.objects for select to authenticated
  using (bucket_id = 'bukti' and public.punya('manajemen','operasional','pengirim','pengelola'));
