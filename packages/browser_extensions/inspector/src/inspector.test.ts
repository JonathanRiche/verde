import { afterEach, describe, expect, test } from "bun:test";
import { createBoxModel, createInspector } from "./inspector";
import type { InspectorAnyEvent } from "./types";

class FakeElement {
  readonly nodeType = 1;
  readonly tagName: string;
  id = "";
  className: unknown = "";
  textContent = "";
  value = "";
  hidden = false;
  disabled = false;
  type = "";
  rows = 1;
  placeholder = "";
  tabIndex = 0;
  readonly style: Record<string, string> = {
    setProperty(this: Record<string, string>, name: string, val: string) {
      this[name] = val;
    },
  } as unknown as Record<string, string>;
  readonly dataset: Record<string, string> = {};
  readonly attributes = new Map<string, string>();
  readonly children: FakeElement[] = [];
  parentElement: FakeElement | null = null;
  readonly listeners = new Map<string, ((event: unknown) => void)[]>();
  rect = { left: 10, top: 20, width: 100, height: 40, right: 110, bottom: 60 };

  constructor(tagName: string) {
    this.tagName = tagName.toUpperCase();
  }

  get isConnected(): boolean {
    let cur: FakeElement | null = this;
    while (cur) {
      if (cur.tagName === "HTML") return true;
      cur = cur.parentElement;
    }
    return false;
  }

  get classList() {
    const raw =
      typeof this.className === "string" ? this.className : (this.getAttribute("class") ?? "");
    return raw.split(/\s+/).filter(Boolean);
  }

  setAttribute(name: string, val: string): void {
    this.attributes.set(name, val);
    if (name === "id") this.id = val;
    if (name === "class" && typeof this.className === "string") this.className = val;
  }

  getAttribute(name: string): string | null {
    return this.attributes.get(name) ?? null;
  }

  hasAttribute(name: string): boolean {
    return this.attributes.has(name);
  }

  removeAttribute(name: string): void {
    this.attributes.delete(name);
  }

  appendChild(child: FakeElement): FakeElement {
    child.parentElement = this;
    this.children.push(child);
    return child;
  }

  append(...nodes: FakeElement[]): void {
    for (const node of nodes) this.appendChild(node);
  }

  remove(): void {
    if (!this.parentElement) return;
    const idx = this.parentElement.children.indexOf(this);
    if (idx >= 0) this.parentElement.children.splice(idx, 1);
    this.parentElement = null;
  }

  replaceChildren(...nodes: FakeElement[]): void {
    for (const c of this.children) c.parentElement = null;
    this.children.length = 0;
    this.append(...nodes);
  }

  addEventListener(type: string, fn: (event: unknown) => void): void {
    const list = this.listeners.get(type) ?? [];
    list.push(fn);
    this.listeners.set(type, list);
  }

  removeEventListener(type: string, fn: (event: unknown) => void): void {
    const list = this.listeners.get(type);
    if (!list) return;
    const idx = list.indexOf(fn);
    if (idx >= 0) list.splice(idx, 1);
  }

  dispatch(type: string, event: Record<string, unknown> = {}): void {
    for (const fn of [...(this.listeners.get(type) ?? [])]) fn(event);
  }

  closest(selector: string): FakeElement | null {
    let cur: FakeElement | null = this;
    while (cur) {
      if (selector.startsWith("#") && cur.id === selector.slice(1)) return cur;
      if (
        selector.startsWith("[") &&
        selector.endsWith("]") &&
        cur.hasAttribute(selector.slice(1, -1))
      ) {
        return cur;
      }
      cur = cur.parentElement;
    }
    return null;
  }

  getBoundingClientRect() {
    return this.rect;
  }

  focus(): void {}
  select(): void {}

  querySelector(selector: string): FakeElement | null {
    for (const child of this.children) {
      if (selector.startsWith("#") && child.id === selector.slice(1)) return child;
      if (child.tagName.toLowerCase() === selector.toLowerCase()) return child;
      const found = child.querySelector(selector);
      if (found) return found;
    }
    return null;
  }
}

const origElement = globalThis.Element;
const origHtmlElement = globalThis.HTMLElement;
const origNode = globalThis.Node;
const origAnchor = globalThis.HTMLAnchorElement;
const origWindow = globalThis.window;

function setupFakeDom() {
  const html = new FakeElement("html");
  const body = new FakeElement("body");
  html.appendChild(body);
  const docListeners = new Map<string, ((event: unknown) => void)[]>();
  const rafQueue = new Map<number, () => void>();
  let nextRafId = 1;

  const fakeWin = {
    innerWidth: 1200,
    innerHeight: 800,
    devicePixelRatio: 1,
    scrollX: 0,
    scrollY: 0,
    dispatchEvent: () => true,
    getComputedStyle: () => ({
      borderLeftWidth: "0px",
      borderRightWidth: "0px",
      borderTopWidth: "0px",
      borderBottomWidth: "0px",
      paddingLeft: "0px",
      paddingRight: "0px",
      paddingTop: "0px",
      paddingBottom: "0px",
      marginLeft: "0px",
      marginRight: "0px",
      marginTop: "0px",
      marginBottom: "0px",
    }),
    requestAnimationFrame(cb: () => void) {
      const id = nextRafId++;
      rafQueue.set(id, cb);
      return id;
    },
    cancelAnimationFrame(id: number) {
      rafQueue.delete(id);
    },
    flushRaf() {
      const batch = [...rafQueue.entries()];
      rafQueue.clear();
      for (const [, cb] of batch) cb();
    },
  };

  const fakeDoc = {
    documentElement: html,
    body,
    defaultView: fakeWin,
    createElement: (tag: string) => new FakeElement(tag),
    createElementNS: (_ns: string, tag: string) => new FakeElement(tag),
    elementsFromPoint: () => [] as FakeElement[],
    elementFromPoint: () => null as FakeElement | null,
    addEventListener(type: string, fn: (event: unknown) => void) {
      const list = docListeners.get(type) ?? [];
      list.push(fn);
      docListeners.set(type, list);
    },
    removeEventListener(type: string, fn: (event: unknown) => void) {
      const list = docListeners.get(type);
      if (!list) return;
      const idx = list.indexOf(fn);
      if (idx >= 0) list.splice(idx, 1);
    },
    dispatch(type: string, event: Record<string, unknown>) {
      for (const fn of [...(docListeners.get(type) ?? [])]) fn(event);
    },
  };

  (globalThis as Record<string, unknown>).Element = FakeElement;
  (globalThis as Record<string, unknown>).HTMLElement = FakeElement;
  (globalThis as Record<string, unknown>).Node = { ELEMENT_NODE: 1 };
  (globalThis as Record<string, unknown>).HTMLAnchorElement = class extends FakeElement {};
  (globalThis as Record<string, unknown>).window = fakeWin;

  return { html, body, fakeDoc, fakeWin };
}

afterEach(() => {
  (globalThis as Record<string, unknown>).Element = origElement;
  (globalThis as Record<string, unknown>).HTMLElement = origHtmlElement;
  (globalThis as Record<string, unknown>).Node = origNode;
  (globalThis as Record<string, unknown>).HTMLAnchorElement = origAnchor;
  (globalThis as Record<string, unknown>).window = origWindow;
});

describe("inspector overlay bugs", () => {
  test("createBoxModel handles SVG elements whose className is SVGAnimatedString", () => {
    setupFakeDom();
    const svg = new FakeElement("svg");
    svg.className = { baseVal: "icon  primary", animVal: "icon  primary" };
    svg.setAttribute("class", "icon  primary");
    expect(() => createBoxModel(svg as unknown as Element)).not.toThrow();
  });

  test("pickTarget ignores document.body, overlay elements, and descendants of ignored containers", () => {
    const { html, body, fakeDoc } = setupFakeDom();
    const ignoredContainer = new FakeElement("div");
    ignoredContainer.setAttribute("data-verde-inspector-ignore", "true");
    const ignoredChild = new FakeElement("span");
    ignoredContainer.appendChild(ignoredChild);
    body.appendChild(ignoredContainer);

    const events: InspectorAnyEvent[] = [];
    const inspector = createInspector({
      root: fakeDoc as unknown as Document,
      onEvent: (event) => events.push(event),
    });

    const overlayRoot = html.querySelector("#verde-inspector-overlay-root")!;
    fakeDoc.elementFromPoint = () => body;
    fakeDoc.elementsFromPoint = () => [body, html];
    fakeDoc.dispatch("mousemove", {
      target: body,
      clientX: 10,
      clientY: 10,
      composedPath: () => [body, html],
    });
    fakeDoc.dispatch("mousemove", {
      target: overlayRoot,
      clientX: 10,
      clientY: 10,
      composedPath: () => [overlayRoot, html],
    });
    fakeDoc.elementFromPoint = () => ignoredChild;
    fakeDoc.elementsFromPoint = () => [ignoredChild, ignoredContainer, body];
    fakeDoc.dispatch("mousemove", {
      target: ignoredChild,
      clientX: 10,
      clientY: 10,
      composedPath: () => [ignoredChild, ignoredContainer, body],
    });

    expect(events.filter((e) => e.type === "element:hover")).toHaveLength(0);
    inspector.destroy();
  });

  test("disable or destroy cancels pending submitPrompt animation frames", () => {
    const { html, body, fakeDoc, fakeWin } = setupFakeDom();
    const button = new FakeElement("button");
    button.textContent = "Save";
    body.appendChild(button);

    const events: InspectorAnyEvent[] = [];
    const inspector = createInspector({
      root: fakeDoc as unknown as Document,
      onEvent: (event) => events.push(event),
    });

    fakeDoc.elementsFromPoint = () => [button, body];
    fakeDoc.dispatch("click", {
      target: button,
      button: 0,
      clientX: 20,
      clientY: 30,
      composedPath: () => [button, body],
      preventDefault() {},
      stopPropagation() {},
      stopImmediatePropagation() {},
    });

    const overlayRoot = html.querySelector("#verde-inspector-overlay-root")!;
    const textarea = overlayRoot.querySelector("textarea")!;
    textarea.value = "Make this button blue";
    // Find the submit button (inside promptPanel) and click it via Enter keydown on textarea.
    textarea.dispatch("keydown", {
      key: "Enter",
      metaKey: true,
      ctrlKey: false,
      shiftKey: false,
      preventDefault() {},
      stopPropagation() {},
    });

    expect(overlayRoot.style.visibility).toBe("hidden");
    inspector.disable();
    fakeWin.flushRaf();
    fakeWin.flushRaf();

    expect(events.filter((e) => e.type === "prompt:submitted")).toHaveLength(0);
    inspector.destroy();
  });
});
