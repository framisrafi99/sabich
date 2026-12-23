-- 080_sisa_stok.sql : catatan sisa stok dari rekap lama, dan riwayat penjualan yang bisa ditandai batal (hanya lewat SQL editor)
create table riwayat_stok (
  id        bigint generated always as identity primary key,
  tgl       date not null,
  produk_id uuid not null references produk(id),
  sisa      numeric not null check (sisa >= 0),
  sumber    text not null,
  unique (tgl, produk_id)
);
insert into riwayat_stok(tgl, produk_id, sisa, sumber) select tgl, produk_id, qty, sumber from riwayat_produksi order by id;
drop table riwayat_produksi;
alter table riwayat_stok enable row level security;
create policy riwayat_stok_baca on riwayat_stok for select using (punya('manajemen','operasional','pengelola'));
revoke all on riwayat_stok from anon, authenticated;
grant select on riwayat_stok to authenticated;
create trigger riwayat_stok_kunci before delete or update on riwayat_stok for each row execute function tolak_hapus();

alter table riwayat_penjualan add column batal boolean not null default false, add column alasan_batal text;
drop policy riwayat_baca on riwayat_penjualan;
create policy riwayat_baca on riwayat_penjualan for select using (not batal and punya('manajemen','operasional','pengelola'));

-- stok sekarang = sisa terakhir yang dicatat (akhir hari) dikurangi penjualan sesudahnya
insert into mutasi_stok(produk_id, jenis, qty, catatan, waktu)
select distinct on (s.produk_id) s.produk_id, 'hitung', s.sisa::int, 'Sisa stok dari rekap', (s.tgl + time '23:59') at time zone 'Asia/Makassar'
from riwayat_stok s join produk p on p.id = s.produk_id and p.jenis = 'beku' order by s.produk_id, s.tgl desc;
insert into mutasi_stok(produk_id, jenis, qty, catatan, waktu)
select m.produk_id, 'jual', -sum(b.qty)::int, 'Penjualan dari rekap', (r.tgl + time '12:00') at time zone 'Asia/Makassar'
from mutasi_stok m join riwayat_baris b on b.produk_id = m.produk_id join riwayat_penjualan r on r.id = b.riwayat_id and not r.batal and r.tgl > (m.waktu at time zone 'Asia/Makassar')::date
where m.catatan = 'Sisa stok dari rekap' group by m.produk_id, r.tgl;
