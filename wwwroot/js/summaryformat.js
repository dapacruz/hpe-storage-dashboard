// The PDF / Word choice when emailing executive summaries, shared by the summary page and the Executive Summaries
// dialog.

// The PDF / Word choice: PDF only when the server has a browser to print it; the last choice is remembered.
export function setFormats(select, mail) {
  const pdf = select.querySelector('option[value=pdf]');
  pdf.disabled = !mail.pdf;
  pdf.textContent = mail.pdf ? 'PDF' : 'PDF (not available)';
  select.title = mail.pdf ? 'Attach the summary as a PDF or a Word document' : mail.pdfWhy;
  let saved = null;
  try { saved = localStorage.getItem('hpeDashSummaryFormat'); } catch { /* ignore */ }
  select.value = mail.pdf && saved !== 'docx' ? 'pdf' : 'docx';
  if (!select.dataset.watch) {
    select.dataset.watch = '1';
    select.addEventListener('change', () => { try { localStorage.setItem('hpeDashSummaryFormat', select.value); } catch { /* ignore */ } });
  }
}
