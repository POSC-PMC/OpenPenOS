#!/usr/bin/env python3
"""Compile manual.html into an 8-page A4 PDF with DOM overflow and image checks."""

from pathlib import Path
import sys
from playwright.sync_api import sync_playwright
from pypdf import PdfReader


def main() -> int:
    out_dir = Path(__file__).resolve().parent
    html_path = out_dir / "manual.html"
    pdf_path = out_dir / "OpenFalcon-介绍手册.pdf"

    if not html_path.is_file():
        print(f"ERROR: Missing HTML source: {html_path}", file=sys.stderr)
        return 1

    with sync_playwright() as p:
        browser = p.chromium.launch(
            executable_path="/usr/bin/chromium",
            headless=True,
            args=[
                "--no-sandbox",
                "--disable-gpu",
                "--allow-file-access-from-files",
            ],
        )
        try:
            page = browser.new_page(viewport={"width": 1240, "height": 1754})
            page.goto(html_path.resolve().as_uri(), wait_until="networkidle")
            page.evaluate("() => document.fonts.ready")
            page.emulate_media(media="print")

            audit = page.evaluate(
                """() => {
                    const pages = Array.from(document.querySelectorAll('.page'));
                    const imgs = Array.from(document.querySelectorAll('img')).map((img) => ({
                        src: img.getAttribute('src'),
                        complete: img.complete,
                        naturalWidth: img.naturalWidth,
                        naturalHeight: img.naturalHeight,
                    }));

                    const overflows = [];
                    pages.forEach((el, idx) => {
                        const prevOverflow = el.style.overflow;
                        el.style.overflow = 'visible';
                        const ch = el.clientHeight;
                        const sh = el.scrollHeight;
                        const cw = el.clientWidth;
                        const sw = el.scrollWidth;
                        el.style.overflow = prevOverflow;
                        if (sh > ch + 2 || sw > cw + 2) {
                            overflows.push({
                                page: idx + 1,
                                clientHeight: ch,
                                scrollHeight: sh,
                                deltaY: sh - ch,
                                clientWidth: cw,
                                scrollWidth: sw,
                                deltaX: sw - cw,
                            });
                        }
                    });

                    return {
                        pageCount: pages.length,
                        imgs,
                        overflows,
                    };
                }"""
            )

            if audit["pageCount"] != 8:
                print(
                    f"ERROR: Expected 8 .page elements, got {audit['pageCount']}",
                    file=sys.stderr,
                )
                return 2

            broken_imgs = [
                img
                for img in audit["imgs"]
                if not img["complete"] or img["naturalWidth"] <= 0
            ]
            if broken_imgs:
                print(f"ERROR: Broken images detected: {broken_imgs}", file=sys.stderr)
                return 3

            if audit["overflows"]:
                print(
                    f"ERROR: Page overflow detected: {audit['overflows']}",
                    file=sys.stderr,
                )
                return 4

            page.pdf(
                path=str(pdf_path),
                format="A4",
                print_background=True,
                prefer_css_page_size=True,
            )
        finally:
            browser.close()

    reader = PdfReader(str(pdf_path))
    actual_pages = len(reader.pages)
    if actual_pages != 8:
        print(
            f"ERROR: Expected 8 PDF pages, got {actual_pages}",
            file=sys.stderr,
        )
        return 5

    print(
        f"SUCCESS: Generated {pdf_path} ({actual_pages} pages, {len(audit['imgs'])} images verified, 0 overflows)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
