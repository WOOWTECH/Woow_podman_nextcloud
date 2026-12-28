#!/usr/bin/env python3
"""CI only (.github/office-browser-e2e/run.sh): run tests/office_browser.py with a fault in its browser page.

    page_fault.py <fault> <test file>

The fault is a script that Playwright runs at the start of every frame of the page the test opens (an init
script). The test file itself runs unchanged.

  welcome-click-lost  the frame of Collabora's welcome overlay stops every click event on #welcome-close before
                      the overlay's own handler sees it: the test's click event does not close the overlay, so
                      the test has to fall back to Escape
  welcome-stuck       the same, and every frame also stops the Escape key: nothing the test does closes the
                      overlay, so the test has to fail with its 'welcome overlay stayed open' assertion

Each stopped event is logged in the page console as 'ci-fault: ...' and printed here, so the run shows that the
fault acted and on what.
"""
import runpy
import sys

from playwright.sync_api import Browser

# The page's own scripts could replace console.log later; an init script runs before any of them.
PRELUDE = "const ciFaultLog = console.log.bind(console);\n"
STOP_WELCOME_CLICK = r"""
if (location.pathname.endsWith('/welcome/welcome.html')) {
  window.addEventListener('click', (event) => {
    if (event.target instanceof Element && event.target.closest('#welcome-close')) {
      event.stopImmediatePropagation();
      event.preventDefault();
      ciFaultLog('ci-fault: click event on #welcome-close stopped');
    }
  }, true);
}
"""
STOP_ESCAPE = r"""
for (const type of ['keydown', 'keypress', 'keyup']) {
  window.addEventListener(type, (event) => {
    if (event.key === 'Escape' || event.keyCode === 27) {
      event.stopImmediatePropagation();
      event.preventDefault();
      ciFaultLog('ci-fault: Escape ' + type + ' stopped');
    }
  }, true);
}
"""
FAULTS = {
    "welcome-click-lost": STOP_WELCOME_CLICK,
    "welcome-stuck": STOP_WELCOME_CLICK + STOP_ESCAPE,
}


def fault_script(fault: str) -> str:
    return "(() => {\n" + PRELUDE + FAULTS[fault] + "})();\n"


def main() -> None:
    if len(sys.argv) != 3 or sys.argv[1] not in FAULTS:
        sys.exit(f"usage: page_fault.py <{'|'.join(FAULTS)}> <test file>")
    fault, test = sys.argv[1:3]
    script = fault_script(fault)
    new_page = Browser.new_page

    def new_page_with_fault(self, *args, **kwargs):
        page = new_page(self, *args, **kwargs)
        page.on("console", lambda message: print(message.text, flush=True) if message.text.startswith("ci-fault: ") else None)
        page.add_init_script(script=script)
        print(f"ci-fault: {fault} set for every frame of the page", flush=True)
        return page

    Browser.new_page = new_page_with_fault
    sys.argv = [test]
    runpy.run_path(test, run_name="__main__")


if __name__ == "__main__":
    main()
