// second-mate.js - Second Mate activity view (#/second-mate): shows each home's second-mate
// status, 24h counts, and recent decisions/rulings separately from commander approvals.
import { html, useState } from "./html.js";

const M = window.AppModel;

export function SecondMatePage({ data }) {
  const [homeFilter, setHomeFilter] = useState("");
  const homes = ((data && data.homes) || []).filter((h) => h.snapshot && h.snapshot.second_mate);
  const enabled = homes.filter((h) => h.snapshot.second_mate.mode !== "off" || (h.snapshot.second_mate.recent || []).length > 0);
  const shown = enabled.filter((h) => !homeFilter || h.name === homeFilter);
  const rows = [];
  for (const h of shown) {
    const sm = h.snapshot.second_mate;
    for (const r of sm.recent || []) rows.push(Object.assign({ home: h.name }, r));
  }
  rows.sort((a, b) => String(b.ts || "").localeCompare(String(a.ts || "")));

  return html`<main class="a-main">
    <header class="a-head">
      <div class="a-head-l"><h1>Second Mate</h1></div>
      ${enabled.length > 1 ? html`<div class="row-flex">
        <button class=${"btn sm" + (!homeFilter ? " primary" : " ghost")} onClick=${() => setHomeFilter("")}>All homes</button>
        ${enabled.map((h) => html`<button key=${h.name} class=${"btn sm" + (homeFilter === h.name ? " primary" : " ghost")}
          onClick=${() => setHomeFilter(h.name)}>${h.name}</button>`)}
      </div>` : null}
    </header>
    <div class="page-body">
      ${!enabled.length ? html`<p class="dt-empty">The second mate is off in every home. Enable it in a home's <code>config</code> with <code>CHARTROOM_SECOND_MATE=on</code> (or <code>shadow</code>) and start the service on the brain.</p>` : html`
        <div class="u-grid">
          ${shown.map((h) => {
            const sm = h.snapshot.second_mate;
            const c = sm.counts_24h || {};
            const st = sm.alive ? "ok" : "warn";
            return html`<article key=${h.name} class=${"u-row u-st-" + st}>
              <header class="u-row-h">
                <span class="u-agent">${h.name}</span>
                <span class="faint">${sm.mode}${sm.model ? " · " + sm.model : ""}</span>
                <span class="grow"></span>
                <span class=${"u-state u-s-" + st}>${sm.alive ? "running" : "stopped"}</span>
              </header>
              <div class="u-plan faint">Last 24h: ${c.answered || 0} answered · ${c.nudged || 0} nudged · ${c.verified || 0} verified · ${c.escalated || 0} escalated · ${c.fast_escalated || 0} fast-escalated</div>
              <footer class="u-foot faint">
                <span>${sm.in_flight ? sm.in_flight + " in flight" : "idle"}</span>
                <span>${sm.last_heartbeat ? "heartbeat " + M.agoText(sm.last_heartbeat) : "no heartbeat"}</span>
              </footer>
            </article>`;
          })}
        </div>
        <section class="t-sec">
          <h2 class="i-h">Recent decisions (${rows.length})</h2>
          ${!rows.length ? html`<p class="faint">No second-mate activity recorded yet.</p>` : html`
            <ol class="feed">
              ${rows.map((r, i) => html`<li key=${i} class="ev">
                <span class="tl-dot"></span>
                <span class="grow">
                  <b>${r.home}</b>${" "}
                  ${r.task ? html`<a class="link" href=${"#/t/" + encodeURIComponent(r.home) + "/" + encodeURIComponent(r.task)}>${r.task}</a>` : null}
                  ${" "}<span class="route">${r.mode === "shadow" ? "shadow · " : ""}${r.action || r.wake_kind}</span>
                  ${r.ruling ? html` <span class="route">ruling ${r.ruling}</span>` : null}
                  ${r.ref ? html` <span class="faint">(${r.ref})</span>` : null}
                  ${r.note ? html` — ${r.note}` : null}
                </span>
                <span class="faint">${r.ts ? M.agoText(r.ts) : ""}</span>
              </li>`)}
            </ol>`}
        </section>
      `}
    </div>
  </main>`;
}
