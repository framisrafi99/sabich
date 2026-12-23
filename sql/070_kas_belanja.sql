-- 070_kas_belanja.sql : kas belanja (dana masuk dan belanja harian) dan catatan produksi dari rekap lama
-- Kas tidak bisa dihapus atau diubah; yang salah dibatalkan dengan alasan, lalu dicatat ulang.

create table kas_belanja (
  id           bigint generated always as identity primary key,
  kunci        uuid not null unique default gen_random_uuid(),
  tgl          date not null,
  arah         text not null check (arah in ('masuk','keluar')),
  kategori     text not null check (kategori in ('Dana masuk','Saldo awal','Bahan baku','Kemasan','Operasional','Pengiriman','Konsumsi staf','Lain-lain')),
  keterangan   text not null check (btrim(keterangan) <> ''),
  qty          numeric check (qty > 0),
  satuan       text,
  jumlah       numeric not null check (jumlah > 0),
  sumber       text not null default 'aplikasi',
  batal        boolean not null default false,
  alasan_batal text,
  dibatalkan_oleh uuid,
  oleh         uuid default auth.uid(),
  waktu        timestamptz not null default now(),
  constraint kategori_sesuai_arah check (kategori = 'Saldo awal' or (arah = 'masuk') = (kategori = 'Dana masuk'))
);
create index kas_belanja_tgl on kas_belanja (tgl);

create table riwayat_produksi (
  id        bigint generated always as identity primary key,
  tgl       date not null,
  produk_id uuid not null references produk(id),
  qty       numeric not null check (qty > 0),
  sumber    text not null
);

create function catat_kas(p_kunci uuid, p_tgl date, p_arah text, p_kategori text, p_keterangan text, p_jumlah numeric, p_qty numeric default null, p_satuan text default null) returns bigint
language plpgsql security definer set search_path = public as $$
declare v bigint; v_hari date := (now() at time zone 'Asia/Makassar')::date;
begin
  if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin mencatat belanja.' using errcode = '42501'; end if;
  if p_kunci is null then raise exception 'Kunci pencatatan kosong. Muat ulang halaman.'; end if;
  if p_tgl is null or p_tgl > v_hari then raise exception 'Tanggal tidak boleh lewat dari hari ini.'; end if;
  if p_tgl < v_hari - 62 then raise exception 'Tanggalnya terlalu lama. Periksa lagi.'; end if;
  if coalesce(p_jumlah, 0) <= 0 then raise exception 'Jumlah uang harus lebih dari 0.'; end if;
  if p_kategori is null or p_kategori = 'Saldo awal' then raise exception 'Pilih kategori.'; end if;
  if coalesce(btrim(p_keterangan), '') = '' then raise exception 'Isi keterangannya.'; end if;
  insert into kas_belanja(kunci, tgl, arah, kategori, keterangan, qty, satuan, jumlah)
  values (p_kunci, p_tgl, p_arah, p_kategori, btrim(p_keterangan), p_qty, nullif(btrim(p_satuan), ''), p_jumlah)
  on conflict (kunci) do nothing returning id into v;
  if v is null then select id into v from kas_belanja where kunci = p_kunci; end if;
  return v;
end $$;

create function batal_kas(p_id bigint, p_alasan text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not punya('operasional','pengelola') then raise exception 'Bagianmu tidak punya izin membatalkan catatan ini.' using errcode = '42501'; end if;
  if coalesce(btrim(p_alasan), '') = '' then raise exception 'Isi alasannya.'; end if;
  update kas_belanja set batal = true, alasan_batal = btrim(p_alasan), dibatalkan_oleh = auth.uid() where id = p_id and not batal and kategori <> 'Saldo awal';
  if not found then raise exception 'Catatan ini sudah dibatalkan atau tidak bisa dibatalkan.'; end if;
end $$;

alter table kas_belanja enable row level security;
alter table riwayat_produksi enable row level security;
create policy kas_baca on kas_belanja for select using (punya('manajemen','operasional','pengelola'));
create policy riwayat_produksi_baca on riwayat_produksi for select using (punya('manajemen','operasional','pengelola'));
revoke all on kas_belanja, riwayat_produksi from anon, authenticated;
grant select on kas_belanja, riwayat_produksi to authenticated;
revoke execute on function catat_kas(uuid, date, text, text, text, numeric, numeric, text), batal_kas(bigint, text) from public, anon;
grant execute on function catat_kas(uuid, date, text, text, text, numeric, numeric, text), batal_kas(bigint, text) to authenticated;
create trigger kas_log after insert or update on kas_belanja for each row execute function catat_perubahan();
create trigger kas_tanpa_hapus before delete on kas_belanja for each row execute function tolak_hapus();
create trigger riwayat_produksi_kunci before delete or update on riwayat_produksi for each row execute function tolak_hapus();

-- tagihan lama bisa berisi pecahan pack (misalnya 18 lembar pita isi 5); order baru dari aplikasi tetap bilangan bulat
alter table pesanan_baris alter column qty type numeric(10,2);
