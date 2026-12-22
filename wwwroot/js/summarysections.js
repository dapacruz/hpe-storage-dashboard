// The sections of an executive summary that can be left out, shared by the summary page and the Executive Summaries
// dialog. The server's -SummaryHide sets the default; a choice made here is kept in this browser and sent as hide=
// (a comma-separated list; empty for none) with every summary page, Word download and email.

const KEY = 'hpeDashSummaryHide';

/** The sections left out in this browser, or null when it hasn't chosen (the server's default applies).
 * @returns {string[] | null} */
export function savedHide() {
  try {
    const v = localStorage.getItem(KEY);
    return v === null ? null : v.split(',').filter(Boolean);
  } catch { return null; }
}

/** @param {string[] | null} list null forgets the choice */
export function saveHide(list) {
  try {
    if (list === null) localStorage.removeItem(KEY);
    else localStorage.setItem(KEY, list.join(','));
  } catch { /* storage unavailable: the choice lasts until the page is closed */ }
}

/** The hide= part of a query string for a choice: empty when there is none (the server's default applies).
 * @param {string[] | null} list */
export function hideQuery(list) {
  return list === null ? '' : `hide=${encodeURIComponent(list.join(','))}`;
}

/** A link with hide= added when there's a choice. @param {string} url @param {string[] | null} list */
export function withHide(url, list) {
  const q = hideQuery(list);
  return q ? `${url}${url.includes('?') ? '&' : '?'}${q}` : url;
}

/**
 * One checkbox per section (ticked = shown) in container.
 * @param {HTMLElement} container
 * @param {{ key: string, label: string, detail: string }[]} sections
 * @param {string[]} hide the sections left out now
 * @param {(list: string[]) => void} onChange the sections left out after a tick
 */
export function renderSectionBoxes(container, sections, hide, onChange) {
  container.replaceChildren();
  const boxes = [];
  for (const s of sections) {
    const label = document.createElement('label');
    label.className = 'secbox';
    label.title = s.detail;
    const box = document.createElement('input');
    box.type = 'checkbox';
    box.checked = !hide.includes(s.key);
    box.dataset.key = s.key;
    box.addEventListener('change', () => onChange(boxes.filter(b => !b.checked).map(b => b.dataset.key)));
    boxes.push(box);
    label.append(box, s.label);
    container.append(label);
  }
}
