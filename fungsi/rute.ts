// Fungsi server "rute" (Supabase Edge Function)
// Rahasia: GOOGLE_ROUTES_KEY (hanya server), GOOGLE_MAPS_KEY (kunci peta, dibatasi alamat situs), RUTE_MODE (bawaan motor; isi DRIVE untuk mobil)
const CORS = {
  "Access-Control-Allow-Origin": "https://framisrafi99.github.io",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const jawab = (d: unknown, status = 200) =>
  new Response(JSON.stringify(d), { status, headers: { ...CORS, "Content-Type": "application/json" } });
const sah = (p: any) => p && Number.isFinite(p.lat) && Number.isFinite(p.lng) && p.lat > -9.5 && p.lat < -7.5 && p.lng > 114 && p.lng < 116.5;
const titik = (p: any) => ({ location: { latLng: { latitude: p.lat, longitude: p.lng } } });
const detik = (s: unknown) => parseInt(String(s ?? "0")) || 0;

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return jawab({ error: "Metode tidak didukung." }, 405);
  try {
    // hanya staf yang mengurus pengiriman
    const r = await fetch(Deno.env.get("SUPABASE_URL") + "/rest/v1/rpc/bagian_saya", {
      method: "POST", body: "{}",
      headers: { "Content-Type": "application/json", apikey: req.headers.get("apikey") ?? "", Authorization: req.headers.get("Authorization") ?? "" },
    });
    const bagian = r.ok ? await r.json() : [];
    if (!Array.isArray(bagian) || !bagian.some((b: string) => ["pengirim", "operasional", "manajemen", "pengelola"].includes(b))) {
      return jawab({ error: "Tidak punya akses." }, 403);
    }
    const kRute = Deno.env.get("GOOGLE_ROUTES_KEY"), kPeta = Deno.env.get("GOOGLE_MAPS_KEY");
    const b = await req.json().catch(() => ({}));
    if (b.aksi === "siap") return jawab({ rute: !!kRute, peta: kPeta ?? null });
    if (!kRute) return jawab({ error: "Layanan rute belum diaktifkan." }, 503);

    const T = b.tujuan;
    if (!sah(b.asal) || !Array.isArray(T) || T.length < 1 || T.length > 25 || !T.every(sah)) return jawab({ error: "Titik lokasi tidak sah." }, 400);
    const minta = (lalin: boolean) => fetch("https://routes.googleapis.com/directions/v2:computeRoutes", {
      method: "POST",
      headers: {
        "Content-Type": "application/json", "X-Goog-Api-Key": kRute,
        "X-Goog-FieldMask": "routes.optimizedIntermediateWaypointIndex,routes.legs.duration,routes.legs.distanceMeters,routes.legs.polyline.encodedPolyline",
      },
      // rute pulang-pergi: berangkat dan kembali ke titik asal
      body: JSON.stringify({
        origin: titik(b.asal), destination: titik(b.asal), intermediates: T.map(titik),
        travelMode: Deno.env.get("RUTE_MODE") === "DRIVE" ? "DRIVE" : "TWO_WHEELER",
        routingPreference: lalin ? "TRAFFIC_AWARE" : "TRAFFIC_UNAWARE",
        optimizeWaypointOrder: T.length > 1, languageCode: "id",
      }),
    });
    let lalin = true, g = await minta(true);
    if (g.status === 400) { lalin = false; g = await minta(false); }
    const j = await g.json().catch(() => ({}));
    const rt = j.routes?.[0];
    if (!g.ok || !rt?.legs) {
      console.error("google", g.status, JSON.stringify(j).slice(0, 500));
      return jawab({ error: "Google tidak bisa menghitung rute." }, 502);
    }
    const ix = rt.optimizedIntermediateWaypointIndex, semua = T.map((_: unknown, i: number) => i);
    const urutan = Array.isArray(ix) && [...ix].sort((x, y) => x - y).join() === semua.join() ? ix : semua;
    return jawab({
      urutan, lalin,
      ruas: rt.legs.slice(0, T.length).map((l: any) => ({ detik: detik(l.duration), meter: l.distanceMeters ?? 0, garis: l.polyline?.encodedPolyline ?? "" })),
    });
  } catch (e) {
    console.error(e);
    return jawab({ error: "Layanan rute sedang bermasalah." }, 500);
  }
});
