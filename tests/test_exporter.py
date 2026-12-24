from io import BytesIO
import unittest
import xml.etree.ElementTree as ET
import zipfile

from engine.exporter import export_excel
from engine.schemas import LineItem, ReceiptData, ReceiptValidation

_NS = {"s": "http://schemas.openxmlformats.org/spreadsheetml/2006/main"}


def _read_sheet_rows(xlsx_bytes: bytes, sheet_path: str) -> list[list[str]]:
    with zipfile.ZipFile(BytesIO(xlsx_bytes)) as zf:
        shared: list[str] = []
        if "xl/sharedStrings.xml" in zf.namelist():
            sst = ET.fromstring(zf.read("xl/sharedStrings.xml"))
            for si in sst.findall("s:si", _NS):
                shared.append("".join(t.text or "" for t in si.findall(".//s:t", _NS)))
        sheet = ET.fromstring(zf.read(sheet_path))
        rows: list[list[str]] = []
        for row in sheet.findall(".//s:sheetData/s:row", _NS):
            cells: list[str] = []
            for cell in row.findall("s:c", _NS):
                ctype = cell.attrib.get("t", "")
                if ctype == "inlineStr":
                    cells.append("".join(t.text or "" for t in cell.findall(".//s:t", _NS)))
                else:
                    v = cell.find("s:v", _NS)
                    raw = v.text if (v is not None and v.text is not None) else ""
                    cells.append(shared[int(raw)] if (ctype == "s" and raw) else raw)
            rows.append(cells)
        return rows


class TestExcelExporter(unittest.TestCase):
    def test_export_includes_representative_and_approval_number_as_text(self) -> None:
        receipt = ReceiptData(
            merchant_name="샘플카페",
            business_number="220-81-62517",
            representative="홍길동",
            approval_number="00672345",
            transaction_date="2026-12-06 14:30:00",
            subtotal=4545,
            tax=455,
            discount_amount=1000,
            total_amount=5000,
            items=[LineItem(name="아메리카노", quantity=1, unit_price=5000, amount=5000, confidence=0.98)],
            validation=ReceiptValidation(
                items_sum=5000,
                expected_total=5000,
                diff_amount=0,
                is_balanced=True,
                has_low_confidence=False,
            ),
        )
        xlsx = export_excel([receipt])
        summary_rows = _read_sheet_rows(xlsx, "xl/worksheets/sheet1.xml")
        item_rows = _read_sheet_rows(xlsx, "xl/worksheets/sheet2.xml")

        self.assertEqual(
            summary_rows[0],
            ["번호", "가맹점명", "사업자번호", "대표자", "승인번호", "거래일시", "공급가액", "부가세", "할인금액", "총합계", "품목합계", "검산일치", "차액"],
        )
        # Leading zero on approval_number ("00672345") must survive as text, not become 672345
        self.assertEqual(summary_rows[1][1:6], ["샘플카페", "220-81-62517", "홍길동", "00672345", "2026-12-06 14:30:00"])
        self.assertEqual(summary_rows[1][6:10], ["4545", "455", "1000", "5000"])
        self.assertEqual(item_rows[1][2], "아메리카노")

    def test_balance_columns_are_recomputed_not_read_from_stale_validation(self) -> None:
        items = [LineItem(name="아메리카노", quantity=1, unit_price=5000, amount=5000)]
        stale = ReceiptValidation(
            items_sum=4000, expected_total=5000, diff_amount=1000, is_balanced=False, has_low_confidence=False
        )
        for validation in (None, stale):
            receipt = ReceiptData(merchant_name="샘플카페", total_amount=5000, items=items, validation=validation)
            row = _read_sheet_rows(export_excel([receipt]), "xl/worksheets/sheet1.xml")[1]
            self.assertEqual(row[-3:], ["5000", "OK", "0"], validation)  # the reader skips blank cells

    def test_text_that_looks_like_a_formula_stays_text(self) -> None:
        receipt = ReceiptData(
            merchant_name='=HYPERLINK("http://example.com","상호")',
            business_number="220-81-62517",
            representative="=1+2",
            approval_number="00672345",
            total_amount=5000,
            items=[LineItem(name="=SUM(1,2)", quantity=1, unit_price=5000, amount=5000, barcode="0880100000001")],
        )
        xlsx = export_excel([receipt])
        with zipfile.ZipFile(BytesIO(xlsx)) as zf:
            for sheet in ("xl/worksheets/sheet1.xml", "xl/worksheets/sheet2.xml"):
                self.assertNotIn(b"<f>", zf.read(sheet), sheet)
        summary_rows = _read_sheet_rows(xlsx, "xl/worksheets/sheet1.xml")
        item_rows = _read_sheet_rows(xlsx, "xl/worksheets/sheet2.xml")
        self.assertEqual(summary_rows[1][1], '=HYPERLINK("http://example.com","상호")')
        self.assertEqual(summary_rows[1][3:5], ["=1+2", "00672345"])
        self.assertEqual(item_rows[1][2:4], ["=SUM(1,2)", "0880100000001"])
        self.assertIn("5000", summary_rows[1])  # numbers stay numbers

    def test_url_text_does_not_become_a_link(self) -> None:
        receipt = ReceiptData(
            merchant_name="http://example.com/click",
            business_number="220-81-62517",
            total_amount=5000,
            items=[LineItem(name="mailto:a@example.com", quantity=1, unit_price=5000, amount=5000)],
        )
        with zipfile.ZipFile(BytesIO(export_excel([receipt]))) as zf:
            for sheet in ("xl/worksheets/sheet1.xml", "xl/worksheets/sheet2.xml"):
                self.assertNotIn(b"<hyperlink", zf.read(sheet), sheet)
            self.assertFalse([n for n in zf.namelist() if "_rels/sheet" in n and b"hyperlink" in zf.read(n)])


if __name__ == "__main__":
    unittest.main()
