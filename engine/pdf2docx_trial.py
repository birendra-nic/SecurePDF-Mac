"""Local development adapter invoked inside the DOCX worker's network sandbox."""
from pathlib import Path
import sys

from pdf2docx import Converter

root = Path(sys.argv[1])
converter = Converter(str(root / "input.pdf"))
try:
    converter.convert(str(root / "result.docx"), multi_processing=False, ignore_page_error=False)
finally:
    converter.close()
