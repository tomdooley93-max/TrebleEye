// Notistexterna räknas fram ur det aktuella läget, så ett ångrat mål ger ingen notis och ett rättat lag blir rätt.
// Tabell- och slutspelsreglerna är samma som i svanen/index.html (hockeyTable, resolveRef, winnerOf).
// iPhone lägger själv in raden "from Svanen" mellan titel och text (alltid på engelska sedan iOS 18.5, går inte att ta bort).
// Titeln ska därför säga det viktigaste på egen hand.
// deno-lint-ignore-file no-explicit-any
type Any = any;
export type Ev = { key: string; data: Any };
export type Msg = { title: string; body: string };

const FMT = { periods: 2, tie: "draw", win: 3, draw: 1, otWin: 2, otLoss: 1 };

export function score(m: Any): [number, number] {
  let h = 0, a = 0;
  for (const e of m.events || []) if (e.type === "goal") { if (e.team === m.home) h++; else a++; }
  return [h, a];
}
function winnerOf(m: Any): string | null {
  const [h, a] = score(m);
  return h > a ? m.home : a > h ? m.away : m.decided ? m.decided.team : null;
}
const fxMatch = (S: Any, f: Any) => f.matchId ? S.matches.find((m: Any) => m.id === f.matchId) : null;
const fxDone = (S: Any, f: Any) => fxMatch(S, f)?.status === "done";

function groupTable(S: Any, g: string): string[] {
  const fx = S.sched.fixtures.filter((f: Any) => f.g === g), f = { ...FMT, ...(S.settings || {}) };
  const ids = new Set(fx.flatMap((x: Any) => [x.home, x.away])), rows: Any = {};
  for (const t of S.teams) if (ids.has(t.id)) rows[t.id] = { id: t.id, gf: 0, ga: 0, pts: 0 };
  const played = new Set(fx.map((x: Any) => x.matchId).filter(Boolean));
  for (const m of S.matches) {
    if (!played.has(m.id) || m.status !== "done") continue;
    const [h, a] = score(m), H = rows[m.home], A = rows[m.away];
    if (!H || !A) continue;
    H.gf += h; H.ga += a; A.gf += a; A.ga += h;
    const w = winnerOf(m), ot = !!m.decided || (h !== a && m.period === "OT");
    if (!w) { H.pts += +f.draw; A.pts += +f.draw; }
    else { const W = w === m.home ? H : A, L = W === H ? A : H; W.pts += ot ? +f.otWin : +f.win; L.pts += ot ? +f.otLoss : 0; }
  }
  return (Object.values(rows) as Any[]).sort((x, y) => y.pts - x.pts || (y.gf - y.ga) - (x.gf - x.ga) || y.gf - x.gf).map((r) => r.id);
}
export function resolveRef(S: Any, r: Any): string | null {
  if (typeof r === "string") return r;
  if (r?.g) return S.sched.fixtures.filter((f: Any) => f.g === r.g).every((f: Any) => fxDone(S, f)) ? groupTable(S, r.g)[r.pos - 1] ?? null : null;
  if (r?.w) { const f = S.sched.fixtures.find((x: Any) => x.no === r.w), m = f && fxMatch(S, f); return m?.status === "done" ? winnerOf(m) : null; }
  return null;
}
/** Första ospelade matchen i schemat där båda lagen är klara. Inget om en match redan pågår. */
export function nextFixture(S: Any): { stage: string; home: string; away: string } | null {
  if (!S.sched || S.matches.some((m: Any) => m.status === "live")) return null;
  for (const f of S.sched.fixtures) {
    if (fxMatch(S, f)) continue;
    const home = resolveRef(S, f.home), away = resolveRef(S, f.away);
    if (home && away) return { stage: f.stage, home, away };
  }
  return null;
}
function champion(S: Any): string | null {
  const fx = S.sched?.fixtures || [], fin = fx.find((f: Any) => f.stage === "Final");
  if (fin) { const m = fxMatch(S, fin); return m?.status === "done" ? winnerOf(m) : null; }
  return S.sched && S.sched.fmt !== "grp" && fx.length && fx.every((f: Any) => fxDone(S, f)) ? groupTable(S, "*")[0] ?? null : null;
}

/** Texten för en händelse till någon med valen `kinds`, eller null om den inte ska skickas. */
export function compose(S: Any, ev: Ev, kinds: string[]): Msg | null {
  const [type] = ev.key.split(":"), d = ev.data || {}, has = (k: string) => kinds.includes(k);
  if (type === "hej") return { title: "Notiserna är påslagna", body: "Vi hörs när det händer något på isen." };
  const team = (id: string) => S.teams.find((t: Any) => t.id === id)?.name ?? "Okänt lag";
  const who = (id: string) => { for (const t of S.teams) for (const p of t.players) if (p.id === id) return p.name; return "Okänd"; };
  const m = d.m ? S.matches.find((x: Any) => x.id === d.m) : null;
  const line = (x: Any) => { const [h, a] = score(x); return `${team(x.home)} ${h}–${a} ${team(x.away)}`; };
  const stage = (x: Any) => S.sched?.fixtures.find((f: Any) => f.id === x.fx)?.stage;

  if (type === "goal" || type === "pen") {
    const e = m?.events.find((x: Any) => x.id === d.e);
    if (!e || !has(type)) return null;
    if (type === "goal") return { title: `MÅL! ${line(m)}`, body: `${who(e.player)} för ${team(e.team)}${e.assist ? `, assist ${who(e.assist)}` : ""}` };
    return { title: `Utvisning: ${who(e.player)}, ${e.min} min`, body: `${team(e.team)}${e.note ? `. ${e.note}` : ""}` };
  }
  if (type === "start") {
    if (!m || m.status !== "live" || !has("start")) return null;
    const s = stage(m);
    return { title: s && s !== "Gruppspel" ? `Nedsläpp: ${s}` : "Nedsläpp!", body: `${team(m.home)} – ${team(m.away)}` };
  }
  if (type === "end") {
    if (!m || m.status !== "done") return null;
    const nx = has("next") ? nextFixture(S) : null;
    const nxT = nx && `${nx.stage === "Gruppspel" ? "" : nx.stage + ": "}${team(nx.home)} – ${team(nx.away)}`;
    if (has("end")) {
      const ch = champion(S), how = m.decided ? (m.decided.how === "so" ? " efter straffar" : " efter förlängning") : "";
      const w = m.decided ? `${team(m.decided.team)} vann${how}. ` : "";
      const tail = ch && !nx ? `${team(ch)} är hockeymästare!` : nxT ? `Nästa match: ${nxT}` : "";
      return { title: `Slut: ${line(m)}`, body: (w + tail).trim() || "Matchen är färdigspelad." };
    }
    return nxT ? { title: "Nästa match startar snart", body: nxT } : null;
  }
  if (type === "jager") return has("jager") ? { title: "Jäger-paus!", body: `${who(d.p)} tar en shot. Skål!` } : null;
  if (type === "fk") {
    // Dold igen innan notisen hann iväg: skicka inget
    return S.fk?.show && has("fk") ? { title: "Femkampens resultat är här", body: "Tävlingsledningen har släppt resultatlistan. Öppna appen och se hur det gick." } : null;
  }
  return null;
}
