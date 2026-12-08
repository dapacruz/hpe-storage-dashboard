// Editor-only typing for VS Code's JavaScript checking (jsconfig.json); never loaded by the page.
// querySelector/closest/event targets are typed as plain Element, but the page only ever looks up HTML
// elements, so give Element the HTMLElement members the page uses instead of casting at every call.
interface Element {
  readonly dataset: DOMStringMap;
  hidden: boolean | 'until-found';
  readonly selectionStart?: number | null;
  readonly selectionEnd?: number | null;
  readonly offsetParent: Element | null;
  focus(options?: FocusOptions): void;
}
