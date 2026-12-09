// Page-wide UI helpers: the error banner, toggle buttons, and scrolling to the table or to an array's row.
import { $ } from './format.js';

// The banner is a live region: only touch it when the message changes, so a repeated error isn't re-announced every poll.
export function showError(msg) { const b = $('banner'); if (b.textContent === msg) return; b.textContent = msg; b.style.display = msg ? 'block' : 'none'; }

export function setOn(b, on) { b.classList.toggle('on', on); b.setAttribute('aria-pressed', String(on)); }

// Smooth scrolling once the page has rendered.
export const scrollBehavior = () => document.documentElement.classList.contains('motion') ? 'smooth' : 'auto';

// Brings the Arrays/Volumes table's card into view.
export const scrollToTable = () => $('rows').closest('.card').scrollIntoView({ behavior: scrollBehavior(), block: 'start' });

// An array's row in the table, or undefined when it isn't shown.
export const arrayRow = name =>
  [...document.querySelectorAll('#rows tr.row')].find(tr => tr.querySelector('a.array')?.firstChild?.textContent === name);

// After the next frame (so a just-opened detail panel is in place), scrolls an array's row into view. With
// orTable, the table itself is scrolled to when the row isn't shown.
/** @param {string} name @param {{ block?: ScrollLogicalPosition, orTable?: boolean }} [options] */
export function scrollToArrayRow(name, { block = 'start', orTable = false } = {}) {
  requestAnimationFrame(() => {
    const row = arrayRow(name);
    if (row) row.scrollIntoView({ behavior: scrollBehavior(), block });
    else if (orTable) $('rows').scrollIntoView({ behavior: scrollBehavior(), block });
  });
}
