-- 061_riwayat.sql : riwayat penjualan dari sistem lama (Accurate) dan tagihan saldo awal
-- Riwayat hanya untuk Laporan: bukan order, tidak menggerakkan stok, tidak bisa diubah dari aplikasi.

create table riwayat_penjualan (
  id             bigint generated always as identity primary key,
  sumber         text not null default 'accurate',
  nomor          text not null unique,
  tgl            date not null,
  pelanggan_id   uuid references pelanggan(id),
  nama_pelanggan text not null,
  subtotal       numeric not null check (subtotal >= 0),
  diskon         numeric not null default 0 check (diskon >= 0),
  total          numeric not null check (total >= 0),
  dibayar        numeric not null default 0 check (dibayar >= 0),
  tgl_lunas      date
);
create index riwayat_tgl on riwayat_penjualan (tgl);
create table riwayat_baris (
  id          bigint generated always as identity primary key,
  riwayat_id  bigint not null references riwayat_penjualan(id),
  produk_id   uuid references produk(id),
  nama_produk text not null,
  qty         numeric not null check (qty > 0),
  satuan      text not null,
  harga       numeric not null check (harga >= 0),
  total       numeric not null check (total >= 0)
);
create index riwayat_baris_induk on riwayat_baris (riwayat_id);

alter table riwayat_penjualan enable row level security;
alter table riwayat_baris enable row level security;
create policy riwayat_baca on riwayat_penjualan for select using (punya('manajemen','operasional','pengelola'));
create policy riwayat_baris_baca on riwayat_baris for select using (punya('manajemen','operasional','pengelola'));
revoke all on riwayat_penjualan, riwayat_baris from anon, authenticated;
grant select on riwayat_penjualan, riwayat_baris to authenticated;
create trigger riwayat_kunci before delete or update on riwayat_penjualan for each row execute function tolak_hapus();
create trigger riwayat_baris_kunci before delete or update on riwayat_baris for each row execute function tolak_hapus();

-- tagihan saldo awal: faktur lama yang belum lunas, supaya bisa ditagih dan dibayar di aplikasi
alter table pesanan add column saldo_awal boolean not null default false;
drop index satu_order_per_hari;
create unique index satu_order_per_hari on pesanan (pelanggan_id, tgl_kirim) where jenis = 'kiriman' and status <> 'batal' and not saldo_awal;

-- tagihan saldo awal tidak boleh dibatalkan atau diubah nilainya dari aplikasi (pembayaran tetap bisa dicatat)
create function jaga_saldo_awal() returns trigger language plpgsql as $$
begin
  if old.saldo_awal and (new.status is distinct from old.status or new.total is distinct from old.total
     or new.pelanggan_id is distinct from old.pelanggan_id or new.saldo_awal is distinct from old.saldo_awal) and not public.jalur_resmi() then
    raise exception 'Tagihan saldo awal tidak bisa dibatalkan atau diubah di sini.';
  end if;
  return new;
end $$;
create trigger pesanan_saldo_awal before update on pesanan for each row execute function jaga_saldo_awal();
