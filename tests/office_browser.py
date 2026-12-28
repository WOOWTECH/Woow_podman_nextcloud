#!/usr/bin/env python3
"""Open a temporary ODT in Nextcloud Office using a real Chromium browser, edit it and save it.

Exit 0 only when the typed text reached Nextcloud through Collabora's save (read back over WebDAV).
Every wait is bounded: Collabora's word count of the document (it shows shortly after the document
canvas), its first-run welcome overlay (closed when it shows, skipped when it does not), the word count
after typing (the edit reached the document) and the saved text in WebDAV (the save reached Nextcloud;
a read that fails is tried again within that bound).
"""
import base64
import http.client
import io
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zipfile

from playwright.sync_api import Error as PlaywrightError
from playwright.sync_api import sync_playwright

INITIAL_TEXT = "Initial Podman Office document"
TYPED_TEXT = " Verified office save"
# Collabora's status bar for the one paragraph (characters include spaces).
INITIAL_COUNT = "4 words, 30 characters"  # INITIAL_TEXT
EDITED_COUNT = "7 words, 51 characters"  # INITIAL_TEXT + TYPED_TEXT
WORD_COUNT = re.compile(r"\d+ words?, \d+ characters?")
# Bounds in seconds.
CANVAS_TIMEOUT = 60
COUNT_TIMEOUT = 60  # the count shows about 0.5 s after the canvas on a fresh install
WELCOME_WAIT = 10  # how long the welcome overlay may take to show up; no overlay is fine
EDIT_TIMEOUT = 30
SAVE_TIMEOUT = 60
READ_TIMEOUT = 30  # one WebDAV request
# A WebDAV request that can work when tried again: an HTTP error, no answer in time (TimeoutError), a refused
# or dropped connection (ConnectionError, RemoteDisconnected among them) or a broken response (HTTPException).
RETRYABLE = (urllib.error.URLError, TimeoutError, ConnectionError, http.client.HTTPException)


def configured_public_url() -> str:
    env_file = Path.home() / ".config/nextcloud/nextcloud.env"
    if env_file.is_file():
        for line in env_file.read_text().splitlines():
            if line.startswith("NEXTCLOUD_PUBLIC_URL="):
                return line.partition("=")[2].strip()
    return "http://127.0.0.1:18081"


def admin_password() -> str:
    return subprocess.check_output(
        ["podman", "secret", "inspect", "--showsecret", "--format", "{{.SecretData}}", "nextcloud-admin-password"],
        text=True,
    ).strip()


class Dav:
    """The test document in the user's files, over WebDAV."""

    def __init__(self, base: str, user: str, password: str, name: str):
        self.url = f"{base}/remote.php/dav/files/{user}/{name}"
        self.token = base64.b64encode(f"{user}:{password}".encode()).decode()

    def request(self, method: str, data: bytes | None = None, timeout: float | None = None):
        headers = {"Authorization": f"Basic {self.token}", "Content-Type": "application/vnd.oasis.opendocument.text"}
        request = urllib.request.Request(self.url, data=data, method=method, headers=headers)
        return urllib.request.urlopen(request, timeout=READ_TIMEOUT if timeout is None else timeout)

    def content_xml(self, timeout: float | None = None) -> str:
        with self.request("GET", timeout=timeout) as response:
            body = response.read()
        with zipfile.ZipFile(io.BytesIO(body)) as archive:
            return archive.read("content.xml").decode()


def make_odt() -> bytes:
    content = f'''<?xml version="1.0" encoding="UTF-8"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" office:version="1.2"><office:body><office:text><text:p>{INITIAL_TEXT}</text:p></office:text></office:body></office:document-content>'''.encode()
    manifest = b'''<?xml version="1.0" encoding="UTF-8"?><manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2"><manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.text"/><manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/></manifest:manifest>'''
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as archive:
        archive.writestr("mimetype", "application/vnd.oasis.opendocument.text", compress_type=zipfile.ZIP_STORED)
        archive.writestr("content.xml", content)
        archive.writestr("META-INF/manifest.xml", manifest)
    return out.getvalue()


def word_counts(frame) -> list[str]:
    """The word counts Collabora shows in the frame right now (none while the status bar is not filled in)."""
    try:
        return WORD_COUNT.findall(frame.locator("body").inner_text(timeout=5000))
    except PlaywrightError:  # the frame is still loading or navigating
        return []


def wait_for_word_count(frame, wanted: str, timeout: float, failure: str) -> float:
    """Seconds until the status bar shows wanted; AssertionError(failure, what it showed) after timeout."""
    started = time.monotonic()
    while True:
        seen = word_counts(frame)
        if wanted in seen:
            return time.monotonic() - started
        if time.monotonic() - started >= timeout:
            raise AssertionError(f"{failure}: the status bar did not show '{wanted}' within {timeout:.0f} s "
                                 f"(it showed: {', '.join(seen) or 'no word count'})")
        frame.page.wait_for_timeout(250)


def hidden(locator, timeout_ms: int) -> bool:
    try:
        locator.wait_for(state="hidden", timeout=timeout_ms)
        return True
    except PlaywrightError:
        return False


def close_welcome(page, office_frame) -> str:
    """Collabora's first-run welcome overlay: close it when it shows up, go on when it does not."""
    overlay = office_frame.locator(".iframe-welcome-wrap").first
    deadline = time.monotonic() + WELCOME_WAIT
    while not overlay.is_visible():
        if time.monotonic() >= deadline:
            return f"none shown within {WELCOME_WAIT} s"
        page.wait_for_timeout(250)
    # #welcome-close is an empty <div> whose cross is drawn by CSS: Playwright never sees it as visible,
    # so click() waits until it times out. Send it the click event its handler listens for instead.
    for _ in range(2):
        welcome = next((frame for frame in page.frames if "/welcome/welcome.html" in frame.url), None)
        if welcome is None:
            break
        try:
            welcome.wait_for_load_state("load", timeout=10000)
            welcome.locator("#welcome-close").dispatch_event("click", timeout=5000)
        except PlaywrightError:
            pass
        if hidden(overlay, 5000):
            return "closed with a click event on #welcome-close"
    page.keyboard.press("Escape")
    if hidden(overlay, 5000):
        return "closed with Escape"
    raise AssertionError("Collabora's welcome overlay stayed open (click event on #welcome-close, then Escape)")


def wait_for_saved_text(dav: Dav, text: str, timeout: float) -> float:
    """Seconds until text is in the document Nextcloud serves; AssertionError after timeout.
    A read that fails is tried again until the bound (RETRYABLE, or a document caught mid-save); each read
    gets at most the time left (at least 1 s). The failure names what the last read gave."""
    started = time.monotonic()
    deadline = started + timeout
    while True:
        time.sleep(2)
        try:
            found = text in dav.content_xml(timeout=min(READ_TIMEOUT, max(1.0, deadline - time.monotonic())))
            last = "the saved document does not contain it"
        except RETRYABLE + (zipfile.BadZipFile, KeyError) as error:
            found, last = False, f"{type(error).__name__}: {error}"
        if found:
            return time.monotonic() - started
        if time.monotonic() >= deadline:
            raise AssertionError(f"Office edit did not reach Nextcloud WebDAV within {timeout:.0f} s of saving ({last})")


def delete_document(dav: Dav, quiet: bool) -> None:
    """Remove the test document. Collabora can hold its lock (423) for a moment after the browser closed, and a
    request can time out or lose its connection: both are tried again for up to 60 s.
    quiet: the test already failed, so a cleanup error is printed and that failure stays the result."""
    deadline = time.monotonic() + 60
    while True:
        try:
            with dav.request("DELETE") as response:
                print("cleanup:", response.status)
            return
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return
            if error.code == 423 and time.monotonic() < deadline:
                time.sleep(3)
                continue
            if not quiet:
                raise
            failure = f"HTTP {error.code}"
        except RETRYABLE as error:  # no answer in time, a refused or dropped connection
            if time.monotonic() < deadline:
                time.sleep(3)
                continue
            if not quiet:
                raise
            failure = f"{type(error).__name__}: {error}"
        print(f"cleanup: the test document was not deleted ({failure})", file=sys.stderr)
        return


def main():
    base = (os.environ.get("NEXTCLOUD_TEST_URL") or configured_public_url()).rstrip("/")
    user = os.environ.get("NEXTCLOUD_TEST_USER", "admin")
    password = admin_password()
    name = f"office-browser-{uuid.uuid4().hex[:12]}.odt"
    dav = Dav(base, user, password, name)
    with dav.request("PUT", make_odt()) as response:
        assert response.status in (201, 204)
    passed = False
    try:
        with sync_playwright() as p:
            browser = p.chromium.launch(headless=True)
            page = browser.new_page(viewport={"width": 1440, "height": 900}, locale="en-US")
            diagnostics = []
            page.on("framenavigated", lambda frame: diagnostics.append(("frame", urllib.parse.urlsplit(frame.url).path)))
            page.on("requestfailed", lambda request: diagnostics.append(("request failed", urllib.parse.urlsplit(request.url).path, request.failure)))
            page.on("response", lambda response: diagnostics.append(("HTTP", response.status, urllib.parse.urlsplit(response.url).path)) if response.status >= 400 else None)
            page.on("console", lambda message: diagnostics.append(("console error", urllib.parse.urlsplit(message.location.get("url", "")).path)) if message.type == "error" else None)
            page.goto(base + "/login", wait_until="domcontentloaded", timeout=30000)
            page.locator("#user").fill(user)
            page.locator("#password").fill(password)
            page.locator("button[type=submit]").click()
            page.wait_for_url("**/apps/dashboard/**", timeout=30000)
            page.goto(base + "/apps/files/", wait_until="domcontentloaded", timeout=30000)
            file = page.get_by_text(name, exact=True)
            file.wait_for(state="visible", timeout=30000)
            file.dblclick()
            # The editor iframe is created only after Nextcloud finishes its WOPI setup.
            # Wait for that event and catch the Files UI's explicit failure message.
            deadline = time.monotonic() + 90
            office_frame = None
            while time.monotonic() < deadline:
                office_frame = next((frame for frame in page.frames if "/cool.html?" in frame.url), None)
                if office_frame is not None:
                    break
                if page.get_by_text("Document loading failed", exact=True).count():
                    print(f"Office load diagnostics: {diagnostics[-20:]}", file=sys.stderr)
                    page.screenshot(path="/tmp/nextcloud-office-editor-missing.png")
                    raise AssertionError("Nextcloud reported that Collabora could not load the document")
                page.wait_for_timeout(1000)
            if office_frame is None:
                paths = [urllib.parse.urlsplit(frame.url).path for frame in page.frames]
                print(f"Office iframe missing; page={urllib.parse.urlsplit(page.url).path}; frames={paths}; diagnostics={diagnostics[-20:]}", file=sys.stderr)
                page.screenshot(path="/tmp/nextcloud-office-editor-missing.png")
                raise AssertionError("Nextcloud did not open the Collabora editor")
            try:
                office_frame.locator("#document-canvas").wait_for(state="visible", timeout=CANVAS_TIMEOUT * 1000)
                # The status bar fills in after the canvas shows: wait for the document's own word count.
                seconds = wait_for_word_count(office_frame, INITIAL_COUNT, COUNT_TIMEOUT, "ODT content was not loaded")
                print(f"loaded: the status bar shows '{INITIAL_COUNT}' {seconds:.1f} s after the document canvas")
                print(f"welcome overlay: {close_welcome(page, office_frame)}")
                office_frame.locator("#document-canvas").click(position={"x": 350, "y": 150})
                page.keyboard.press("Control+End")
                page.keyboard.type(TYPED_TEXT)
                seconds = wait_for_word_count(office_frame, EDITED_COUNT, EDIT_TIMEOUT, "Typing did not change the document")
                print(f"edited: the status bar shows '{EDITED_COUNT}' {seconds:.1f} s after typing")
                page.keyboard.press("Control+s")
                seconds = wait_for_saved_text(dav, TYPED_TEXT.strip(), SAVE_TIMEOUT)
                print(f"saved: WebDAV serves the typed text {seconds:.1f} s after Control+S")
            except (AssertionError, PlaywrightError):
                print(f"Office editor diagnostics: {diagnostics[-20:]}", file=sys.stderr)
                raise
            print("Collabora opened, edited, and saved ODT through WOPI")
            browser.close()
        passed = True
    finally:
        delete_document(dav, quiet=not passed)


if __name__ == "__main__":
    main()
