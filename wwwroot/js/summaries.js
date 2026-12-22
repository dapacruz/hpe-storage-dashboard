// The Executive Summaries dialog: links to the fleet summary and each array's summary page (summary.html), and
// emailing the fleet summary (one document) or the summaries of the ticked arrays (or all of them) as PDF or Word.
import { $, el } from './format.js';
import { state } from './state.js';
import { setFormats } from './summaryformat.js';
import { savedHide, saveHide, withHide, renderSectionBoxes } from './summarysections.js';

const selected = new Set();
// The sections left out in this browser, or null: the server's -SummaryHide default (shared with the summary page).
/** @type {string[] | null} */
let hideChoice = savedHide();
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
  const fleet = el('li', 'sumfleet');
  const fleetLabel = el('label');
  fleetLabel.append(el('span', 'sumbox'), el('span', 'sumname', 'Fleet overview'), el('span', 'sumstate', `${rows.length} array${rows.length === 1 ? '' : 's'}`));
  const fleetOpen = /** @type {HTMLAnchorElement} */ (el('a', 'sumopen', 'Open ↗'));
  fleetOpen.href = withHide('summary.html?fleet=1', hideChoice);
  fleetOpen.target = '_blank';
  fleetOpen.rel = 'noopener';
  fleetOpen.title = 'View or print the fleet summary: what needs attention across the arrays, with links to each array\'s summary';
  fleet.append(fleetLabel, fleetOpen);
  list.append(fleet);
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
    open.href = withHide(`summary.html?array=${encodeURIComponent(r.Name)}`, hideChoice);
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
  $('sumSendFleet').disabled = !can || state.rows.length === 0;
}

async function loadMail() {
  try {
    mail = await (await fetch('api/summary/mail', { cache: 'no-store' })).json();
  } catch {
    mail = null;
  }
  if (mail && !$('sumTo').value) $('sumTo').value = mail.recipients || '';
  renderSchedule(mail && mail.schedule);
  renderSections();
  if (mail && !mail.sending) setFormats($('sumFormat'), mail);
  if (!mail) setStatus('Could not reach the server.', 'bad');
  else if (!mail.enabled) setStatus(mail.why, 'bad');
  else if (mail.sending) setStatus('Sending…');
  else if (mail.last) setStatus(mail.last.text, mail.last.ok ? 'good' : 'bad');
  else setStatus('');
  renderCount();
  return mail;
}

// The sections that can be left out: ticked = shown. The server's -SummaryHide decides until this browser chooses.
function renderSections() {
  hideChoice = savedHide();
  if (!mail || !mail.sections) return;
  const hide = hideChoice ?? mail.hide ?? [];
  renderSectionBoxes($('sumSections'), mail.sections, hide, list => { hideChoice = list; saveHide(list); renderSections(); renderList(); });
  $('sumSectionsTitle').textContent = hide.length ? `Sections shown (${hide.length} left out)` : 'Sections shown';
  const label = key => mail.sections.find(x => x.key === key)?.label ?? key;
  $('sumSectionsDefault').textContent = `The server leaves out: ${(mail.hide || []).length ? mail.hide.map(label).join(', ') : 'nothing'}.`;
  $('sumSectionsReset').hidden = hideChoice === null;
}

// The monthly email (-SummaryEmailDay), when it's set up.
function renderSchedule(s) {
  const p = $('sumSched');
  p.hidden = !s;
  if (!s) return;
  const next = new Date(s.next).toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' });
  p.textContent = `Monthly: the fleet summary (with every array's summary) is emailed on day ${s.day} of the month at ${s.time} ` +
    `(server time) as ${s.format === 'pdf' ? 'PDF' : 'Word'} to ${s.recipients}. Next: ${next}.`;
}

// which: 'selected', 'all' (a document per array) or 'fleet' (one document).
async function send(which) {
  const format = $('sumFormat').value;
  const to = $('sumTo').value;
  /** @type {any} */
  const body = which === 'fleet' ? { fleet: true, to, format } : which === 'all' ? { all: true, to, format } : { arrays: [...selected], to, format };
  if (hideChoice !== null) body.hide = hideChoice;
  const count = which === 'selected' ? selected.size : state.rows.length;
  setStatus(which === 'fleet' ? `${format === 'pdf' ? 'Printing' : 'Generating'} the fleet summary and sending…`
    : `${format === 'pdf' ? 'Printing' : 'Generating'} ${count} summar${count === 1 ? 'y' : 'ies'} and sending…`);
  $('sumSendSel').disabled = $('sumSendAll').disabled = $('sumSendFleet').disabled = true;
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
  $('sumSectionsReset').addEventListener('click', () => { hideChoice = null; saveHide(null); renderSections(); renderList(); });
  // A click on the backdrop (outside the dialog box) closes it.
  dlg.addEventListener('click', e => {
    const box = dlg.getBoundingClientRect();
    if (e.target === dlg && (e.clientX < box.left || e.clientX > box.right || e.clientY < box.top || e.clientY > box.bottom)) dlg.close();
  });
  $('sumAll').addEventListener('click', () => { for (const r of state.rows) selected.add(r.Name); renderList(); });
  $('sumNone').addEventListener('click', () => { selected.clear(); renderList(); });
  $('sumSendSel').addEventListener('click', () => send('selected'));
  $('sumSendAll').addEventListener('click', () => send('all'));
  $('sumSendFleet').addEventListener('click', () => send('fleet'));
}
