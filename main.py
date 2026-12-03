from pathlib import Path
import tkinter as tk
from tkinter import filedialog, messagebox
from tkinter.scrolledtext import ScrolledText

from engine import EngineConfig, LineItem, ReceiptData, ReceiptOcrEngine, export_excel


class ReceiptReviewApp:
    """Local Tkinter review & edit GUI built on top of ReceiptOcrEngine."""

    def __init__(self, root: tk.Tk) -> None:
        self.root = root
        self.root.title("CampusFlow Receipt OCR & Excel Settlement")
        self.root.geometry("1100x700")

        self.auto_crop_var = tk.BooleanVar(value=True)
        self.lighting_var = tk.BooleanVar(value=True)
        self.enhance_var = tk.BooleanVar(value=False)
        self.unwarp_var = tk.BooleanVar(value=False)
        self.doc_ori_var = tk.BooleanVar(value=False)

        self._engine_cache_key: tuple[bool, bool, bool, bool, bool] | None = None
        self.engine: ReceiptOcrEngine | None = None
        self.current_file: Path | None = None
        self.current_receipt: ReceiptData | None = None
        self.item_entries: list[tuple[tk.Entry, tk.Entry, tk.Entry, tk.Entry, str]] = []

        self._build_ui()

    def _get_engine(self) -> ReceiptOcrEngine:
        key = (
            self.auto_crop_var.get(),
            self.lighting_var.get(),
            self.enhance_var.get(),
            self.unwarp_var.get(),
            self.doc_ori_var.get(),
        )
        if self.engine is None or self._engine_cache_key != key:
            cfg = EngineConfig(
                auto_crop_receipt=key[0],
                normalize_lighting=key[1],
                enhance_contrast=key[2],
                use_doc_unwarping=key[3],
                use_doc_orientation_classify=key[4],
            )
            self.engine = ReceiptOcrEngine(cfg)
            self._engine_cache_key = key
        return self.engine

    def _build_ui(self) -> None:
        top = tk.Frame(self.root, padx=10, pady=8)
        top.pack(fill="x")

        tk.Button(top, text="영수증 열기 (PDF/이미지)", command=self.open_file).pack(side="left")
        tk.Button(top, text="다시 인식", command=self.reprocess_current).pack(side="left", padx=6)
        tk.Button(top, text="엑셀 저장", command=self.save_excel, fg="green").pack(
            side="left", padx=6
        )

        tk.Checkbutton(top, text="배경 자동 크롭", variable=self.auto_crop_var).pack(
            side="left", padx=4
        )
        tk.Checkbutton(top, text="그림자 보정", variable=self.lighting_var).pack(
            side="left", padx=4
        )
        tk.Checkbutton(top, text="대비 보정", variable=self.enhance_var).pack(
            side="left", padx=4
        )
        tk.Checkbutton(top, text="구김 펴기(Unwarp)", variable=self.unwarp_var).pack(
            side="left", padx=4
        )
        tk.Checkbutton(top, text="문서 회전 감지", variable=self.doc_ori_var).pack(
            side="left", padx=4
        )

        self.status_label = tk.Label(self.root, text="파일을 선택해 주세요.", fg="#555", anchor="w", padx=12)
        self.status_label.pack(fill="x")

        body = tk.PanedWindow(self.root, orient=tk.HORIZONTAL, sashwidth=6)
        body.pack(fill="both", expand=True, padx=10, pady=6)

        # Left pane: structured metadata + editable items
        left_pane = tk.Frame(body)
        body.add(left_pane, minsize=540)

        meta_frame = tk.LabelFrame(left_pane, text="영수증 기본 정보", padx=10, pady=8)
        meta_frame.pack(fill="x", pady=4)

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
            tk.Label(meta_frame, text=label, width=12, anchor="w").grid(
                row=row_idx, column=0, pady=2
            )
            entry = tk.Entry(meta_frame, width=38)
            entry.grid(row=row_idx, column=1, pady=2, sticky="ew")
            self.meta_entries[key] = entry
        meta_frame.columnconfigure(1, weight=1)

        self.items_frame = tk.LabelFrame(left_pane, text="품목 내역 (수정 가능)", padx=10, pady=8)
        self.items_frame.pack(fill="both", expand=True, pady=6)

        # Right pane: Raw OCR output viewer for transparency & debugging
        right_pane = tk.LabelFrame(body, text="OCR 인식 원문 (줄 번호 / 신뢰도 / 텍스트)", padx=8, pady=8)
        body.add(right_pane, minsize=360)

        self.raw_text = ScrolledText(right_pane, wrap="none", font=("Menlo", 11))
        self.raw_text.pack(fill="both", expand=True)

    def open_file(self) -> None:
        path = filedialog.askopenfilename(
            title="영수증 파일 선택",
            filetypes=[
                ("Receipt files", "*.pdf *.jpg *.jpeg *.png *.webp *.heic"),
                ("All files", "*.*"),
            ],
        )
        if not path:
            return
        self.current_file = Path(path)
        self.reprocess_current()

    def reprocess_current(self) -> None:
        if self.current_file is None:
            messagebox.showinfo("안내", "먼저 영수증 파일을 선택해 주세요.")
            return
        self.status_label.config(text=f"인식 중... ({self.current_file.name})", fg="#1D4ED8")
        self.root.update_idletasks()
        try:
            engine = self._get_engine()
            receipt = engine.process(self.current_file)
            self.current_receipt = receipt
            self._populate(receipt)
        except Exception as exc:
            self.status_label.config(text=f"오류: {exc}", fg="red")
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

        for col, title in enumerate(["품목명", "수량", "단가", "금액", "추천 교정"]):
            tk.Label(self.items_frame, text=title, font=("TkDefaultFont", 10, "bold")).grid(
                row=0, column=col, padx=4, pady=2
            )

        low_thresh = self.engine.config.low_confidence_threshold if self.engine else 0.80
        for row_idx, item in enumerate(receipt.items, start=1):
            bg = "#FFF3CD" if item.confidence < low_thresh else "white"
            e_name = tk.Entry(self.items_frame, width=28, bg=bg)
            e_qty = tk.Entry(self.items_frame, width=6, bg=bg)
            e_unit = tk.Entry(self.items_frame, width=10, bg=bg)
            e_amt = tk.Entry(self.items_frame, width=12, bg=bg)

            e_name.insert(0, item.name)
            e_qty.insert(0, str(item.quantity))
            e_unit.insert(0, "" if item.unit_price is None else str(item.unit_price))
            e_amt.insert(0, str(item.amount))

            e_name.grid(row=row_idx, column=0, padx=3, pady=2, sticky="ew")
            e_qty.grid(row=row_idx, column=1, padx=3, pady=2)
            e_unit.grid(row=row_idx, column=2, padx=3, pady=2)
            e_amt.grid(row=row_idx, column=3, padx=3, pady=2)

            if item.suggested_name:
                def _apply_suggestion(entry: tk.Entry = e_name, sug: str = item.suggested_name) -> None:
                    entry.delete(0, tk.END)
                    entry.insert(0, sug)

                tk.Button(
                    self.items_frame,
                    text=f"→ {item.suggested_name}",
                    fg="#1D4ED8",
                    command=_apply_suggestion,
                ).grid(row=row_idx, column=4, padx=3, pady=2, sticky="w")

            self.item_entries.append((e_name, e_qty, e_unit, e_amt, item.barcode))
        self.items_frame.columnconfigure(0, weight=1)

        # Populate Raw OCR viewer
        self.raw_text.delete("1.0", tk.END)
        for idx, line in enumerate(receipt.raw_lines, start=1):
            self.raw_text.insert(
                tk.END,
                f"[{idx:02d}] ({line.avg_confidence:.2f}) {line.text}\n",
            )

        val = receipt.validation
        if val and val.is_balanced and not val.warnings:
            self.status_label.config(
                text=f"완료 ({len(receipt.items)}건 품목) — 검산 일치 (OK)", fg="green"
            )
        elif val and val.is_balanced and val.warnings:
            warn = " / ".join(val.warnings)
            self.status_label.config(
                text=f"검산 일치 ({len(receipt.items)}건 품목) — 참고: {warn}", fg="#B45309"
            )
        elif val:
            warn = " / ".join(val.warnings) if val.warnings else f"차액: {val.diff_amount:,}"
            self.status_label.config(
                text=f"검산 확인 필요 ({len(receipt.items)}건 품목) — {warn}", fg="red"
            )

    def _collect_edited_receipt(self) -> ReceiptData:
        def _to_int(val: str) -> int | None:
            cleaned = val.replace(",", "").strip()
            return int(cleaned) if cleaned else None

        items: list[LineItem] = []
        for e_name, e_qty, e_unit, e_amt, barcode in self.item_entries:
            name = e_name.get().strip()
            if not name:
                continue
            items.append(
                LineItem(
                    name=name,
                    quantity=_to_int(e_qty.get()) or 1,
                    unit_price=_to_int(e_unit.get()),
                    amount=_to_int(e_amt.get()) or 0,
                    barcode=barcode,
                )
            )

        return ReceiptData(
            merchant_name=self.meta_entries["merchant_name"].get().strip(),
            business_number=self.meta_entries["business_number"].get().strip(),
            transaction_date=self.meta_entries["transaction_date"].get().strip(),
            subtotal=_to_int(self.meta_entries["subtotal"].get()),
            tax=_to_int(self.meta_entries["tax"].get()),
            total_amount=_to_int(self.meta_entries["total_amount"].get()),
            items=items,
            validation=self.current_receipt.validation if self.current_receipt else None,
            file_hash=self.current_receipt.file_hash if self.current_receipt else "",
            receipt_fingerprint=(
                self.current_receipt.receipt_fingerprint if self.current_receipt else ""
            ),
            image_path=self.current_receipt.image_path if self.current_receipt else "",
            duplicate_of_id=self.current_receipt.duplicate_of_id if self.current_receipt else None,
            duplicate_reason=(
                self.current_receipt.duplicate_reason if self.current_receipt else ""
            ),
        )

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
        save_result = None
        if self.engine is not None:
            fname = self.current_file.name if self.current_file else ""
            save_result = self.engine.learn(
                edited,
                source_filename=fname,
                source_file=self.current_file,
            )
        if save_result is None:
            target_msg = "로컬 사전 DB 반영 완료"
        elif save_result.is_duplicate:
            if save_result.image_backfilled:
                target_msg = (
                    f"중복 영수증 감지(기존 id={save_result.receipt_id}, 신규 추가 생략) "
                    f"— 누락된 원본 이미지 Storage 업로드 완료"
                )
            else:
                target_msg = (
                    f"중복 영수증 감지(기존 id={save_result.receipt_id}, "
                    f"사유={save_result.duplicate_reason}) — DB 중복 저장 생략"
                )
        else:
            img_note = f", 원본 이미지 보관됨({save_result.image_path})" if save_result.image_path else ""
            target_msg = f"Supabase DB 저장 완료 (id={save_result.receipt_id}{img_note})"
        messagebox.showinfo("완료", f"엑셀 저장 및 {target_msg}:\n{save_path}")


if __name__ == "__main__":
    root = tk.Tk()
    ReceiptReviewApp(root)
    root.mainloop()
