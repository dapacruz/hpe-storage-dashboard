// The Executive Summaries dialog: a link to each array's summary page (summary.html), and emailing the summaries
// of the ticked arrays (or all of them) as PDF or Word documents.
import { $, el } from './format.js';
import { state } from './state.js';
import { setFormats } from './summaryformat.js';

const selected = new Set();
/** @type {any} */
let mail = null;

const statusText = { Up: 'Online', Stale: 'Stale', Down: 'Unreachable', LoginFailed: 'Login failed', Error: 'Error', Checking: 'Checking' };

function setStatus(text, kind = '') {
  const s = $('sumStatus');
  s.textContent = text;
  s.className = 'sumstatus' + (kind ? ' ' + kind : '');
}

function renderList() {
  const list = $('sumList');
  list.replaceChildren();
  const rows = [...state.rows].sort((a, b) => (a.GroupName || a.Name).localeCompare(b.GroupName || b.Name));
  for (const name of [...selected]) if (!rows.some(r => r.Name === name)) selected.delete(name);
  for (const r of rows) {
    const li = el('li');
    const label = el('label');
    const box = /** @type {HTMLInputElement} */ (el('input'));
    box.type = 'checkbox';
    box.checked = selected.has(r.Name);
    box.addEventListener('change', () => { if (box.checked) selected.add(r.Name); else selected.delete(r.Name); renderCount(); });
    const name = el('span', 'sumname', r.GroupName || r.Name);
    if (r.GroupName && r.GroupName !== r.Name) name.title = r.Name;
    label.append(box, name, el('span', 'sumstate ' + (r.Status === 'Up' ? '' : 'off'), statusText[r.Status] || r.Status));
    const open = /** @type {HTMLAnchorElement} */ (el('a', 'sumopen', 'Open ↗'));
    open.href = `summary.html?array=${encodeURIComponent(r.Name)}`;
    open.target = '_blank';
    open.rel = 'noopener';
    open.title = `View, print or edit the notes of ${r.GroupName || r.Name}'s summary`;
    li.append(label, open);
    list.append(li);
  }
  renderCount();
}

function renderCount() {
  $('sumCount').textContent = selected.size ? `${selected.size} of ${state.rows.length} selected` : '';
  const can = mail && mail.enabled && !mail.sending;
  $('sumSendSel').disabled = !can || selected.size === 0;
  $('sumSendAll').disabled = !can;
}

async function loadMail() {
  try {
    mail = await (await fetch('api/summary/mail', { cache: 'no-store' })).json();
  } catch {
    mail = null;
  }
  if (mail && !$('sumTo').value) $('sumTo').value = mail.recipients || '';
  renderSchedule(mail && mail.schedule);
  if (mail && !mail.sending) setFormats($('sumFormat'), mail);
  if (!mail) setStatus('Could not reach the server.', 'bad');
  else if (!mail.enabled) setStatus(mail.why, 'bad');
  else if (mail.sending) setStatus('Sending…');
  else if (mail.last) setStatus(mail.last.text, mail.last.ok ? 'good' : 'bad');
  else setStatus('');
  renderCount();
  return mail;
}

// The monthly email (-SummaryEmailDay), when it's set up.
function renderSchedule(s) {
  const p = $('sumSched');
  p.hidden = !s;
  if (!s) return;
  const next = new Date(s.next).toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' });
  p.textContent = `Monthly: every array's summary is emailed on day ${s.day} of the month at ${s.time} (server time) as ` +
    `${s.format === 'pdf' ? 'PDF' : 'Word'} to ${s.recipients}. Next: ${next}.`;
}

async function send(all) {
  const format = $('sumFormat').value;
  const body = all ? { all: true, to: $('sumTo').value, format } : { arrays: [...selected], to: $('sumTo').value, format };
  const count = all ? state.rows.length : selected.size;
  setStatus(`${format === 'pdf' ? 'Printing' : 'Generating'} ${count} summar${count === 1 ? 'y' : 'ies'} and sending…`);
  $('sumSendSel').disabled = $('sumSendAll').disabled = true;
  try {
    const r = await fetch('api/summary/email', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
    if (!r.ok) throw new Error(await r.text() || `HTTP ${r.status}`);
  } catch (e) {
    setStatus(e.message, 'bad');
    renderCount();
    return;
  }
  // The server sends in the background; check until it's done.
  for (let i = 0; i < 90; i++) {
    await new Promise(res => setTimeout(res, 2000));
    const m = await loadMail();
    if (m && !m.sending) return;
  }
}

export function initSummaries() {
  const dlg = /** @type {HTMLDialogElement} */ ($('sumDialog'));
  $('summariesBtn').addEventListener('click', () => {
    renderList();
    dlg.showModal();
    loadMail();
  });
  $('sumClose').addEventListener('click', () => dlg.close());
  // A click on the backdrop (outside the dialog box) closes it.
  dlg.addEventListener('click', e => {
    const box = dlg.getBoundingClientRect();
    if (e.target === dlg && (e.clientX < box.left || e.clientX > box.right || e.clientY < box.top || e.clientY > box.bottom)) dlg.close();
  });
  $('sumAll').addEventListener('click', () => { for (const r of state.rows) selected.add(r.Name); renderList(); });
  $('sumNone').addEventListener('click', () => { selected.clear(); renderList(); });
  $('sumSendSel').addEventListener('click', () => send(false));
  $('sumSendAll').addEventListener('click', () => send(true));
}
