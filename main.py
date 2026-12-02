from pathlib import Path
import tkinter as tk
from tkinter import filedialog, messagebox

from engine import EngineConfig, LineItem, ReceiptData, ReceiptOcrEngine, export_excel


class ReceiptReviewApp:
    """Local Tkinter review & edit GUI built on top of ReceiptOcrEngine."""

    def __init__(self, root: tk.Tk) -> None:
        self.root = root
        self.root.title("Receipt OCR & Excel Settlement")
        self.engine = ReceiptOcrEngine(EngineConfig())
        self.current_receipt: ReceiptData | None = None
        self.item_entries: list[tuple[tk.Entry, tk.Entry, tk.Entry, tk.Entry]] = []

        self._build_ui()

    def _build_ui(self) -> None:
        top = tk.Frame(self.root, padx=10, pady=8)
        top.pack(fill="x")

        tk.Button(top, text="영수증 열기 (PDF/이미지)", command=self.open_file).pack(side="left")
        tk.Button(top, text="엑셀 저장", command=self.save_excel, fg="green").pack(
            side="left", padx=8
        )
        self.status_label = tk.Label(top, text="파일을 선택해 주세요.", fg="#555")
        self.status_label.pack(side="left", padx=10)

        meta_frame = tk.LabelFrame(self.root, text="영수증 기본 정보", padx=10, pady=8)
        meta_frame.pack(fill="x", padx=10, pady=4)

        self.meta_entries: dict[str, tk.Entry] = {}
        fields = [
            ("merchant_name", "가맹점명"),
            ("business_number", "사업자번호"),
            ("transaction_date", "거래일시"),
            ("subtotal", "공급가액"),
            ("tax", "부가세"),
            ("total_amount", "총합계"),
        ]
        for row_idx, (key, label) in enumerate(fields):
            tk.Label(meta_frame, text=label, width=12, anchor="w").grid(row=row_idx, column=0, pady=2)
            entry = tk.Entry(meta_frame, width=36)
            entry.grid(row=row_idx, column=1, pady=2, sticky="ew")
            self.meta_entries[key] = entry

        self.items_frame = tk.LabelFrame(self.root, text="품목 내역 (수정 가능)", padx=10, pady=8)
        self.items_frame.pack(fill="both", expand=True, padx=10, pady=6)

    def open_file(self) -> None:
        path = filedialog.askopenfilename(
            title="영수증 파일 선택",
            filetypes=[("Receipt files", "*.pdf *.jpg *.jpeg *.png *.webp"), ("All files", "*.*")],
        )
        if not path:
            return
        try:
            receipt = self.engine.process(Path(path))
            self.current_receipt = receipt
            self._populate(receipt)
        except Exception as exc:
            messagebox.showerror("OCR 오류", str(exc))

    def _populate(self, receipt: ReceiptData) -> None:
        values = {
            "merchant_name": receipt.merchant_name,
            "business_number": receipt.business_number,
            "transaction_date": receipt.transaction_date,
            "subtotal": "" if receipt.subtotal is None else str(receipt.subtotal),
            "tax": "" if receipt.tax is None else str(receipt.tax),
            "total_amount": "" if receipt.total_amount is None else str(receipt.total_amount),
        }
        for key, entry in self.meta_entries.items():
            entry.delete(0, tk.END)
            entry.insert(0, values[key])

        for widget in self.items_frame.winfo_children():
            widget.destroy()
        self.item_entries.clear()

        for col, title in enumerate(["품목명", "수량", "단가", "금액"]):
            tk.Label(self.items_frame, text=title, font=("TkDefaultFont", 10, "bold")).grid(
                row=0, column=col, padx=4, pady=2
            )

        for row_idx, item in enumerate(receipt.items, start=1):
            bg = "#FFF3CD" if item.confidence < self.engine.config.low_confidence_threshold else "white"
            e_name = tk.Entry(self.items_frame, width=28, bg=bg)
            e_qty = tk.Entry(self.items_frame, width=6, bg=bg)
            e_unit = tk.Entry(self.items_frame, width=10, bg=bg)
            e_amt = tk.Entry(self.items_frame, width=12, bg=bg)

            e_name.insert(0, item.name)
            e_qty.insert(0, str(item.quantity))
            e_unit.insert(0, "" if item.unit_price is None else str(item.unit_price))
            e_amt.insert(0, str(item.amount))

            e_name.grid(row=row_idx, column=0, padx=3, pady=2)
            e_qty.grid(row=row_idx, column=1, padx=3, pady=2)
            e_unit.grid(row=row_idx, column=2, padx=3, pady=2)
            e_amt.grid(row=row_idx, column=3, padx=3, pady=2)
            self.item_entries.append((e_name, e_qty, e_unit, e_amt))

        val = receipt.validation
        if val and val.is_balanced:
            self.status_label.config(text="검산 일치 (OK)", fg="green")
        elif val:
            self.status_label.config(text=f"검산 확인 필요 (차액: {val.diff_amount:,})", fg="red")

    def _collect_edited_receipt(self) -> ReceiptData:
        def _to_int(val: str) -> int | None:
            cleaned = val.replace(",", "").strip()
            return int(cleaned) if cleaned else None

        items: list[LineItem] = []
        for e_name, e_qty, e_unit, e_amt in self.item_entries:
            name = e_name.get().strip()
            if not name:
                continue
            items.append(
                LineItem(
                    name=name,
                    quantity=_to_int(e_qty.get()) or 1,
                    unit_price=_to_int(e_unit.get()),
                    amount=_to_int(e_amt.get()) or 0,
                )
            )

        receipt = ReceiptData(
            merchant_name=self.meta_entries["merchant_name"].get().strip(),
            business_number=self.meta_entries["business_number"].get().strip(),
            transaction_date=self.meta_entries["transaction_date"].get().strip(),
            subtotal=_to_int(self.meta_entries["subtotal"].get()),
            tax=_to_int(self.meta_entries["tax"].get()),
            total_amount=_to_int(self.meta_entries["total_amount"].get()),
            items=items,
            validation=self.current_receipt.validation if self.current_receipt else None,
        )
        return receipt

    def save_excel(self) -> None:
        if self.current_receipt is None:
            messagebox.showwarning("안내", "먼저 영수증을 열어 OCR을 실행해 주세요.")
            return
        save_path = filedialog.asksaveasfilename(
            title="엑셀 저장",
            defaultextension=".xlsx",
            initialfile="receipt_settlement.xlsx",
            filetypes=[("Excel files", "*.xlsx")],
        )
        if not save_path:
            return
        edited = self._collect_edited_receipt()
        export_excel([edited], output_path=save_path)
        messagebox.showinfo("완료", f"저장되었습니다:\n{save_path}")


if __name__ == "__main__":
    root = tk.Tk()
    ReceiptReviewApp(root)
    root.mainloop()
