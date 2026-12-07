-- =====================================================================
-- SABICH HOUSE — FONDASI v2 (7 Des 2026), menggantikan 001_fondasi
-- Sesuai keputusan ulang kelompok A–G:
--   * Satu orang bisa punya beberapa bagian (staf saling menggantikan)
--   * Bagian: manajemen (Junior), operasional, produksi, pengirim, pengelola (sistem)
--   * Jual selalu per pack; diskon persen ATAU harga khusus per produk
--   * Harga, diskon, kelompok Prioritas, biaya tambahan: lewat USULAN
--     (operasional mengusulkan, manajemen memutuskan)
--   * Tidak ada hapus; semua perubahan tercatat
-- =====================================================================
begin;

-- ---------- bersihkan fondasi lama ----------
drop view  if exists produk_lengkap, pelanggan_lengkap cascade;
drop table if exists log_perubahan, aturan, usulan, diskon, pelanggan, produk, kelompok_produk, penomoran, staf cascade;
drop function if exists peran_saya(), boleh_manajemen(), kode_berikut(text), kunci_nama(text), jaga_kelompok(),
  catat_perubahan(), tolak_hapus() cascade;
drop type if exists peran_staf, jenis_roti, kelompok_pelanggan, cara_bayar, jenis_biaya cascade;

-- ---------- jenis data ----------
create type bagian as enum ('manajemen','operasional','produksi','pengirim','pengelola');
create type jenis_roti as enum ('segar','beku');
create type kelompok_pelanggan as enum ('Reguler','Prioritas');
create type cara_bayar as enum ('tunai','transfer','ditagih');
create type jenis_biaya as enum ('persen','nominal','per_pack');
create type jenis_usulan as enum ('harga_produk','diskon','kelompok_pelanggan','biaya_tambahan');
create type status_usulan as enum ('diusulkan','disetujui','ditolak');

create function kunci_nama(t text) returns text
language sql immutable as $$ select lower(regexp_replace(t, '[^a-zA-Z0-9]', '', 'g')) $$;

-- ---------- staf ----------
create table staf (
  id      uuid primary key default gen_random_uuid(),
  user_id uuid unique,
  email   text unique,
  nama    text not null,
  bagian  bagian[] not null check (cardinality(bagian) > 0),
  aktif   boolean not null default true,
  dibuat  timestamptz not null default now()
);
create function bagian_saya() returns bagian[]
language sql stable security definer set search_path = public as $$
  select coalesce((select s.bagian from staf s where s.user_id = auth.uid() and s.aktif limit 1), '{}'::bagian[])
$$;
create function punya(variadic b bagian[]) returns boolean
language sql stable as $$ select public.bagian_saya() && b $$;
-- true bila dijalankan dari SQL editor (bukan lewat aplikasi) atau dari fungsi keputusan usulan
create function jalur_resmi() returns boolean
language sql stable as $$ select coalesce(current_setting('request.jwt.claims', true), '') = '' or coalesce(current_setting('app.usulan', true), '') = '1' $$;

-- ---------- penomoran ----------
create table penomoran (awalan text primary key, terakhir int not null default 0);
insert into penomoran(awalan) values ('PRD'),('PLG');
create function kode_berikut(p_awalan text) returns text
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update penomoran set terakhir = terakhir + 1 where awalan = p_awalan returning terakhir into n;
  if n is null then raise exception 'Awalan % belum terdaftar', p_awalan; end if;
  return p_awalan || '-' || lpad(n::text, 4, '0');
end $$;
revoke execute on function kode_berikut(text) from public, anon;
grant execute on function kode_berikut(text) to authenticated;

-- ---------- produk ----------
create table kelompok_produk (
  id    smallint generated always as identity primary key,
  nama  text not null unique,
  jenis jenis_roti not null
);
create table produk (
  id            uuid primary key default gen_random_uuid(),
  kode          text unique not null default kode_berikut('PRD'),
  kelompok_id   smallint not null references kelompok_produk(id),
  nama          text not null,
  jenis         jenis_roti not null,
  ukuran_cm     numeric(5,1),
  isi_per_pack  int check (isi_per_pack > 0),
  harga_pack    numeric(14,2) not null check (harga_pack >= 0),
  stok_minimum  int not null default 0 check (stok_minimum >= 0),
  perlu_dicek   text,
  aktif         boolean not null default true,
  dibuat        timestamptz not null default now(),
  constraint segar_tanpa_stok check (jenis = 'beku' or stok_minimum = 0),
  constraint aktif_harus_berharga check (not aktif or harga_pack > 0)
);
create unique index produk_nama_unik on produk (kunci_nama(nama));

-- ---------- pelanggan ----------
create table pelanggan (
  id            uuid primary key default gen_random_uuid(),
  kode          text unique not null default kode_berikut('PLG'),
  nama          text not null,
  alamat        text,
  area          text,
  hp            text,
  lat           double precision,
  lng           double precision,
  kelompok      kelompok_pelanggan not null default 'Reguler',
  cara_bayar    cara_bayar not null default 'tunai',
  tempo_hari    int not null default 0 check (tempo_hari >= 0),
  mungkin_dobel text,
  data_lama     boolean not null default false,
  aktif         boolean not null default true,
  dibuat        timestamptz not null default now(),
  constraint baru_wajib_lengkap check (data_lama or (nullif(trim(alamat),'') is not null and length(regexp_replace(coalesce(hp,''),'\D','','g')) >= 9)),
  constraint ditagih_perlu_tempo check (cara_bayar <> 'ditagih' or tempo_hari > 0),
  constraint titik_lengkap check ((lat is null) = (lng is null))
);
create unique index pelanggan_nama_unik on pelanggan (kunci_nama(nama));

-- ---------- diskon (hanya berisi yang sudah disetujui) ----------
-- produk_id kosong  = diskon persen untuk semua produk pelanggan itu
-- produk_id terisi  = harga khusus per pack untuk produk itu
create table diskon (
  id             uuid primary key default gen_random_uuid(),
  pelanggan_id   uuid not null references pelanggan(id),
  produk_id      uuid references produk(id),
  persen         numeric(5,2) check (persen > 0 and persen <= 100),
  harga_khusus   numeric(14,2) check (harga_khusus > 0),
  berlaku_mulai  date not null default current_date,
  berlaku_sampai date,
  catatan        text,
  aktif          boolean not null default true,
  dibuat         timestamptz not null default now(),
  constraint bentuk_diskon check ((produk_id is null and persen is not null and harga_khusus is null)
                               or (produk_id is not null and harga_khusus is not null and persen is null)),
  constraint masa_wajar check (berlaku_sampai is null or berlaku_sampai >= berlaku_mulai)
);
create index diskon_cari on diskon (pelanggan_id, produk_id);

-- Harga per pack untuk pelanggan pada tanggal tertentu.
-- Harga khusus mengalahkan diskon persen; keduanya tidak dijumlahkan.
create function harga_untuk(p_pelanggan uuid, p_produk uuid, p_tgl date default current_date) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select d.harga_khusus from diskon d where d.aktif and d.pelanggan_id = p_pelanggan and d.produk_id = p_produk
        and d.berlaku_mulai <= p_tgl and (d.berlaku_sampai is null or d.berlaku_sampai >= p_tgl)
      order by d.berlaku_mulai desc, d.dibuat desc limit 1),
    (select round(p.harga_pack * (1 - coalesce(
        (select d.persen from diskon d where d.aktif and d.pelanggan_id = p_pelanggan and d.produk_id is null
            and d.berlaku_mulai <= p_tgl and (d.berlaku_sampai is null or d.berlaku_sampai >= p_tgl)
          order by d.berlaku_mulai desc, d.dibuat desc limit 1), 0) / 100))
       from produk p where p.id = p_produk))
$$;

-- ---------- aturan (satu baris) ----------
create table aturan (
  id                   boolean primary key default true check (id),
  jam_batas_beku       smallint not null default 15 check (jam_batas_beku between 0 and 23),
  jam_batas_segar      smallint not null default 18 check (jam_batas_segar between 0 and 23),
  masa_jual_beku_hari  int not null default 30 check (masa_jual_beku_hari > 0),
  kapasitas_pack_harian int check (kapasitas_pack_harian > 0),      -- kosong = belum dipastikan
  biaya_jenis          jenis_biaya,                                   -- kosong = belum ditetapkan
  biaya_nilai          numeric(14,2) not null default 0 check (biaya_nilai >= 0),
  constraint biaya_lengkap check ((biaya_jenis is null and biaya_nilai = 0) or (biaya_jenis is not null and biaya_nilai > 0)),
  constraint persen_wajar check (biaya_jenis is distinct from 'persen' or biaya_nilai <= 100)
);
insert into aturan default values;

-- ---------- usulan: perubahan yang menyangkut uang ----------
create table usulan (
  id             uuid primary key default gen_random_uuid(),
  jenis          jenis_usulan not null,
  nilai          jsonb not null,
  alasan         text,
  status         status_usulan not null default 'diusulkan',
  diusulkan_oleh uuid default auth.uid(),
  diusulkan_pada timestamptz not null default now(),
  diputus_oleh   uuid,
  diputus_pada   timestamptz,
  catatan_putusan text
);

-- Kolom yang hanya boleh berubah lewat usulan
create function jaga_produk() returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE' and new.harga_pack is distinct from old.harga_pack and not public.jalur_resmi() then
    raise exception 'Harga diubah lewat usulan, lalu disetujui manajemen.';
  end if;
  return new;
end $$;
create trigger produk_jaga before update on produk for each row execute function jaga_produk();

create function jaga_pelanggan() returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE' and new.kelompok is distinct from old.kelompok and not public.jalur_resmi() then
    raise exception 'Kelompok pelanggan diubah lewat usulan, lalu disetujui manajemen.';
  end if;
  if tg_op = 'INSERT' and new.kelompok <> 'Reguler' and not public.jalur_resmi() then
    raise exception 'Pelanggan baru selalu Reguler.';
  end if;
  return new;
end $$;
create trigger pelanggan_jaga before insert or update on pelanggan for each row execute function jaga_pelanggan();

create function jaga_aturan() returns trigger language plpgsql as $$
begin
  if (new.biaya_jenis is distinct from old.biaya_jenis or new.biaya_nilai is distinct from old.biaya_nilai) and not public.jalur_resmi() then
    raise exception 'Biaya tambahan diubah lewat usulan, lalu disetujui manajemen.';
  end if;
  return new;
end $$;
create trigger aturan_jaga before update on aturan for each row execute function jaga_aturan();

create function jaga_diskon() returns trigger language plpgsql as $$
begin
  if not public.jalur_resmi() then raise exception 'Diskon dibuat lewat usulan, lalu disetujui manajemen.'; end if;
  return new;
end $$;
create trigger diskon_jaga before insert or update on diskon for each row execute function jaga_diskon();

create function jaga_usulan() returns trigger language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    if not public.jalur_resmi() then
      new.status := 'diusulkan'; new.diusulkan_oleh := auth.uid(); new.diputus_oleh := null; new.diputus_pada := null;
    end if;
  elsif not public.jalur_resmi() then
    raise exception 'Usulan tidak bisa diubah. Buat usulan baru.';
  end if;
  return new;
end $$;
create trigger usulan_jaga before insert or update on usulan for each row execute function jaga_usulan();

-- Manajemen memutuskan usulan. Aman ditekan berulang: usulan yang sudah diputus ditolak.
create function putuskan_usulan(p_id uuid, p_setuju boolean, p_catatan text default null) returns status_usulan
language plpgsql security definer set search_path = public as $$
declare u usulan; v jsonb;
begin
  if not punya('manajemen') then raise exception 'Hanya manajemen yang bisa memutuskan usulan.'; end if;
  select * into u from usulan where id = p_id for update;
  if not found then raise exception 'Usulan tidak ditemukan.'; end if;
  if u.status <> 'diusulkan' then raise exception 'Usulan ini sudah diputuskan.'; end if;
  if u.diusulkan_oleh = auth.uid() then raise exception 'Usulan sendiri tidak bisa disetujui sendiri.'; end if;
  perform set_config('app.usulan', '1', true);
  v := u.nilai;
  if p_setuju then
    if u.jenis = 'harga_produk' then
      update produk set harga_pack = (v->>'harga_pack')::numeric where id = (v->>'produk_id')::uuid;
      if not found then raise exception 'Produk tidak ditemukan.'; end if;
    elsif u.jenis = 'kelompok_pelanggan' then
      update pelanggan set kelompok = (v->>'kelompok')::kelompok_pelanggan where id = (v->>'pelanggan_id')::uuid;
      if not found then raise exception 'Pelanggan tidak ditemukan.'; end if;
    elsif u.jenis = 'biaya_tambahan' then
      update aturan set biaya_jenis = nullif(v->>'jenis','')::jenis_biaya, biaya_nilai = coalesce((v->>'nilai')::numeric, 0);
    elsif u.jenis = 'diskon' then
      insert into diskon(pelanggan_id, produk_id, persen, harga_khusus, berlaku_mulai, berlaku_sampai, catatan)
      values ((v->>'pelanggan_id')::uuid, nullif(v->>'produk_id','')::uuid, (v->>'persen')::numeric, (v->>'harga_khusus')::numeric,
              coalesce((v->>'berlaku_mulai')::date, current_date), (v->>'berlaku_sampai')::date, u.alasan);
    end if;
  end if;
  update usulan set status = case when p_setuju then 'disetujui' else 'ditolak' end::status_usulan,
         diputus_oleh = auth.uid(), diputus_pada = now(), catatan_putusan = p_catatan where id = p_id;
  return case when p_setuju then 'disetujui' else 'ditolak' end::status_usulan;
end $$;
revoke execute on function putuskan_usulan(uuid, boolean, text) from public, anon;
grant execute on function putuskan_usulan(uuid, boolean, text) to authenticated;

-- ---------- riwayat & larangan hapus ----------
create table log_perubahan (
  id bigint generated always as identity primary key,
  tabel text not null, aksi text not null, data_lama jsonb, data_baru jsonb,
  oleh uuid default auth.uid(), waktu timestamptz not null default now()
);
create function catat_perubahan() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and to_jsonb(old) = to_jsonb(new) then return new; end if;
  insert into log_perubahan(tabel, aksi, data_lama, data_baru)
  values (tg_table_name, tg_op, case when tg_op = 'UPDATE' then to_jsonb(old) end, to_jsonb(new));
  return new;
end $$;
create function tolak_hapus() returns trigger language plpgsql as $$
begin raise exception 'Data % tidak boleh dihapus atau diubah di sini.', tg_table_name; end $$;

do $$ declare t text; begin
  foreach t in array array['staf','kelompok_produk','produk','pelanggan','diskon','aturan','usulan'] loop
    execute format('create trigger %I_log after insert or update on %I for each row execute function catat_perubahan()', t, t);
    execute format('create trigger %I_tanpa_hapus before delete on %I for each row execute function tolak_hapus()', t, t);
  end loop;
  execute 'create trigger log_kunci before delete or update on log_perubahan for each row execute function tolak_hapus()';
end $$;

-- ---------- akses per bagian ----------
do $$ declare t text; begin
  foreach t in array array['staf','penomoran','kelompok_produk','produk','pelanggan','diskon','aturan','usulan','log_perubahan'] loop
    execute format('alter table %I enable row level security', t);
  end loop;
end $$;
-- baca
create policy staf_baca      on staf            for select using (user_id = auth.uid() or punya('manajemen','operasional','pengelola'));
create policy kel_baca       on kelompok_produk for select using (cardinality(bagian_saya()) > 0);
create policy produk_baca    on produk          for select using (cardinality(bagian_saya()) > 0);
create policy aturan_baca    on aturan          for select using (cardinality(bagian_saya()) > 0);
create policy pelanggan_baca on pelanggan       for select using (punya('manajemen','operasional','pengirim','pengelola'));
create policy diskon_baca    on diskon          for select using (punya('manajemen','operasional','pengelola'));
create policy usulan_baca    on usulan          for select using (punya('manajemen','operasional','pengelola'));
create policy log_baca       on log_perubahan   for select using (punya('manajemen','operasional','pengelola'));
-- tulis
create policy staf_kelola      on staf            for all    using (punya('manajemen','pengelola')) with check (punya('manajemen','pengelola'));
create policy kel_tambah       on kelompok_produk for insert with check (punya('operasional','pengelola'));
create policy kel_ubah         on kelompok_produk for update using (punya('operasional','pengelola'));
create policy produk_tambah    on produk          for insert with check (punya('operasional','pengelola'));
create policy produk_ubah      on produk          for update using (punya('operasional','pengelola'));
create policy pelanggan_tambah on pelanggan       for insert with check (punya('operasional','pengelola'));
create policy pelanggan_ubah   on pelanggan       for update using (punya('operasional','pengelola'));
create policy aturan_ubah      on aturan          for update using (punya('operasional','manajemen'));
create policy usulan_tambah    on usulan          for insert with check (punya('operasional','manajemen'));

commit;
