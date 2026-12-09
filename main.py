from dataclasses import dataclass, replace
from pathlib import Path
import tkinter as tk
from tkinter import filedialog, messagebox, ttk
from tkinter.scrolledtext import ScrolledText
from typing import Any

from PIL import Image, ImageOps, ImageTk

from engine import (
    EngineConfig,
    LineItem,
    ReceiptData,
    ReceiptOcrEngine,
    SaveReceiptResult,
    classify_receipt_format,
    export_excel,
    get_supabase_credentials,
    is_valid_korean_biz_number,
    load_images,
    refresh_balance,
)


@dataclass
class _ItemRowWidgets:
    frame: tk.Frame
    e_name: tk.Entry
    e_qty: tk.Entry
    e_unit: tk.Entry
    e_amt: tk.Entry
    barcode: str
    raw_name: str
    confidence: float
    raw_line: str


def _abs_or_none(val: int | None) -> int | None:
    return None if val is None else abs(val)


def _parse_int_safe(val: str) -> int | None:
    cleaned = val.replace(",", "").strip()
    if not cleaned:
        return None
    try:
        return int(cleaned)
    except ValueError:
        return None


class ReceiptReviewApp:
    """Local Tkinter review & edit GUI built on top of ReceiptOcrEngine."""

    def __init__(self, root: tk.Tk) -> None:
        self.root = root
        self.root.title("CampusFlow Receipt OCR & Excel Settlement")
        self.root.geometry("1260x760")

        self.auto_crop_var = tk.BooleanVar(value=True)
        self.lighting_var = tk.BooleanVar(value=True)
        self.enhance_var = tk.BooleanVar(value=False)
        self.unwarp_var = tk.BooleanVar(value=False)
        self.doc_ori_var = tk.BooleanVar(value=False)

        self._engine_model_key: tuple[bool, bool] | None = None
        self.engine: ReceiptOcrEngine | None = None
        self.current_file: Path | None = None
        self.current_receipt: ReceiptData | None = None
        self.item_rows: list[_ItemRowWidgets] = []

        self._preview_pil: Image.Image | None = None
        self._preview_photo: Any = None
        self._preview_zoom: float = 1.0

        self._build_ui()
        self._refresh_db_badge()
        self.root.protocol("WM_DELETE_WINDOW", self._on_close)

    def _on_close(self) -> None:
        if self.engine is not None:
            self.engine.close()
        self.root.destroy()

    def _get_engine(self) -> ReceiptOcrEngine:
        # Only model-loading flags rebuild PaddleOCR; preprocessing toggles update the live config in place
        model_key = (self.unwarp_var.get(), self.doc_ori_var.get())
        if self.engine is None or self._engine_model_key != model_key:
            cfg = EngineConfig(
                auto_crop_receipt=self.auto_crop_var.get(),
                normalize_lighting=self.lighting_var.get(),
                enhance_contrast=self.enhance_var.get(),
                use_doc_unwarping=model_key[0],
                use_doc_orientation_classify=model_key[1],
            )
            new_engine = ReceiptOcrEngine(cfg)
            if self.engine is not None:
                self.engine.close()
            self.engine = new_engine
            self._engine_model_key = model_key
            self._refresh_db_badge()
        else:
            self.engine.config.auto_crop_receipt = self.auto_crop_var.get()
            self.engine.config.normalize_lighting = self.lighting_var.get()
            self.engine.config.enhance_contrast = self.enhance_var.get()
        return self.engine

    def _refresh_db_badge(self) -> None:
        if self.engine is not None:
            label = self.engine.storage_backend_label
            is_supa = self.engine.receipt_store is not None
        else:
            is_supa = get_supabase_credentials() is not None
            label = "Supabase DB" if is_supa else "로컬 SQLite (~/.campusflow/catalog.db)"
        color = "#047857" if is_supa else "#6B7280"
        self.db_badge.config(text=f"[저장 DB: {label}]", fg=color)

    def _build_ui(self) -> None:
        top = tk.Frame(self.root, padx=10, pady=8)
        top.pack(fill="x")

        tk.Button(top, text="영수증 열기 (PDF/이미지)", command=self.open_file).pack(side="left")
        tk.Button(top, text="다시 인식", command=self.reprocess_current).pack(side="left", padx=6)
        tk.Button(
            top,
            text="수정 확정 (DB 반영)",
            command=self.confirm_to_db,
            fg="#1D4ED8",
        ).pack(side="left", padx=6)
        tk.Button(top, text="엑셀 저장", command=self.save_excel, fg="#047857").pack(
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

        status_bar = tk.Frame(self.root, padx=12)
        status_bar.pack(fill="x")
        self.status_label = tk.Label(status_bar, text="파일을 선택해 주세요.", fg="#555", anchor="w")
        self.status_label.pack(side="left", fill="x", expand=True)
        self.db_badge = tk.Label(status_bar, text="", anchor="e", font=("TkDefaultFont", 10, "bold"))
        self.db_badge.pack(side="right")

        body = tk.PanedWindow(self.root, orient=tk.HORIZONTAL, sashwidth=6)
        body.pack(fill="both", expand=True, padx=10, pady=6)

        # Left pane: structured metadata + live balance + scrollable editable items
        left_pane = tk.Frame(body)
        body.add(left_pane, minsize=640)

        meta_frame = tk.LabelFrame(left_pane, text="영수증 기본 정보", padx=10, pady=8)
        meta_frame.pack(fill="x", pady=4)

        self.meta_entries: dict[str, tk.Entry] = {}
        fields = [
            ("merchant_name", "가맹점명"),
            ("business_number", "사업자번호"),
            ("representative", "대표자"),
            ("approval_number", "승인번호"),
            ("transaction_date", "거래일시"),
            ("subtotal", "공급가액"),
            ("tax", "부가세"),
            ("discount_amount", "할인금액"),
            ("total_amount", "총합계"),
        ]
        for row_idx, (key, label) in enumerate(fields):
            tk.Label(meta_frame, text=label, width=12, anchor="w").grid(
                row=row_idx, column=0, pady=2
            )
            entry = tk.Entry(meta_frame, width=38)
            entry.grid(row=row_idx, column=1, pady=2, sticky="ew")
            if key == "total_amount":
                entry.bind("<KeyRelease>", lambda _e: self._update_live_balance())
            self.meta_entries[key] = entry
        self.merchant_hint_label = tk.Label(meta_frame, text="", fg="#047857", anchor="w")
        self.merchant_hint_label.grid(row=0, column=2, padx=6, sticky="w")
        # A known store under this business number, offered but never applied automatically
        self.merchant_suggest_button = tk.Button(
            meta_frame, text="", fg="#1D4ED8", command=self._apply_merchant_suggestion
        )
        self.merchant_suggest_button.grid(row=0, column=3, padx=2, sticky="w")
        self.merchant_suggest_button.grid_remove()
        meta_frame.columnconfigure(1, weight=1)

        # Live arithmetic summary strip
        self.balance_label = tk.Label(
            left_pane,
            text="품목 합계: 0원 | 총합계: - | 차액: -",
            anchor="w",
            padx=6,
            pady=3,
            fg="#374151",
            font=("TkDefaultFont", 10, "bold"),
        )
        self.balance_label.pack(fill="x")

        items_outer = tk.LabelFrame(left_pane, text="품목 내역 (직접 수정 · 행 추가/삭제 가능)", padx=6, pady=6)
        items_outer.pack(fill="both", expand=True, pady=4)

        header = tk.Frame(items_outer)
        header.pack(fill="x", padx=2)
        for text, width in [
            ("품목명", 26),
            ("수량", 5),
            ("단가", 9),
            ("금액", 10),
            ("교정 / 추천", 18),
            ("", 4),
        ]:
            tk.Label(header, text=text, width=width, anchor="w", font=("TkDefaultFont", 10, "bold")).pack(
                side="left", padx=2
            )

        scroll_container = tk.Frame(items_outer)
        scroll_container.pack(fill="both", expand=True)

        self.items_canvas = tk.Canvas(scroll_container, highlightthickness=0)
        items_sb = tk.Scrollbar(scroll_container, orient="vertical", command=self.items_canvas.yview)
        self.items_inner = tk.Frame(self.items_canvas)
        self.items_inner.bind(
            "<Configure>",
            lambda _e: self.items_canvas.configure(scrollregion=self.items_canvas.bbox("all")),
        )
        self._items_window = self.items_canvas.create_window(
            (0, 0), window=self.items_inner, anchor="nw"
        )
        self.items_canvas.bind(
            "<Configure>",
            lambda e: self.items_canvas.itemconfigure(self._items_window, width=e.width),
        )
        self.items_canvas.configure(yscrollcommand=items_sb.set)
        self.items_canvas.pack(side="left", fill="both", expand=True)
        items_sb.pack(side="right", fill="y")

        items_footer = tk.Frame(items_outer, pady=4)
        items_footer.pack(fill="x")
        tk.Button(items_footer, text="+ 품목 추가", command=self._add_blank_item_row).pack(side="left")

        # Right pane: tabbed Original Image Viewer + Raw OCR Output
        right_pane = ttk.Notebook(body)
        body.add(right_pane, minsize=440)

        # Tab 1: Original Receipt Image
        img_tab = tk.Frame(right_pane)
        right_pane.add(img_tab, text="원본 영수증 사진")

        img_ctrl = tk.Frame(img_tab, padx=6, pady=4)
        img_ctrl.pack(fill="x")
        tk.Button(img_ctrl, text="확대 (+)", command=lambda: self._zoom_preview(1.25)).pack(side="left")
        tk.Button(img_ctrl, text="축소 (-)", command=lambda: self._zoom_preview(0.8)).pack(
            side="left", padx=4
        )
        tk.Button(img_ctrl, text="창 맞춤", command=self._fit_preview).pack(side="left", padx=4)
        self.zoom_label = tk.Label(img_ctrl, text="", fg="#555")
        self.zoom_label.pack(side="right")

        img_canvas_wrap = tk.Frame(img_tab)
        img_canvas_wrap.pack(fill="both", expand=True)
        self.img_canvas = tk.Canvas(img_canvas_wrap, bg="#1F2937", highlightthickness=0)
        img_vbar = tk.Scrollbar(img_canvas_wrap, orient="vertical", command=self.img_canvas.yview)
        img_hbar = tk.Scrollbar(img_canvas_wrap, orient="horizontal", command=self.img_canvas.xview)
        self.img_canvas.configure(yscrollcommand=img_vbar.set, xscrollcommand=img_hbar.set)
        img_vbar.pack(side="right", fill="y")
        img_hbar.pack(side="bottom", fill="x")
        self.img_canvas.pack(side="left", fill="both", expand=True)

        # Tab 2: Raw OCR text
        raw_tab = tk.Frame(right_pane)
        right_pane.add(raw_tab, text="OCR 인식 원문")
        self.raw_text = ScrolledText(raw_tab, wrap="none", font=("Menlo", 11))
        self.raw_text.pack(fill="both", expand=True)

    def _load_preview_image(self, file_path: Path) -> None:
        self._preview_pil = None
        self._preview_photo = None
        self.img_canvas.delete("all")
        try:
            if file_path.suffix.lower() == ".pdf":
                pages = load_images(
                    file_path,
                    max_side=1800,
                    auto_crop_receipt=False,
                    normalize_lighting=False,
                )
                if pages:
                    rgb = pages[0][:, :, ::-1]
                    self._preview_pil = Image.fromarray(rgb)
            else:
                with Image.open(file_path) as im:
                    self._preview_pil = ImageOps.exif_transpose(im).convert("RGB")
        except Exception:
            self._preview_pil = None
        if self._preview_pil is not None:
            self._fit_preview()

    def _fit_preview(self) -> None:
        if self._preview_pil is None:
            return
        self.root.update_idletasks()
        cw = max(380, self.img_canvas.winfo_width() - 16)
        w, _ = self._preview_pil.size
        self._preview_zoom = min(1.0, cw / float(max(1, w)))
        self._render_preview()

    def _zoom_preview(self, factor: float) -> None:
        if self._preview_pil is None:
            return
        self._preview_zoom = max(0.15, min(3.0, self._preview_zoom * factor))
        self._render_preview()

    def _render_preview(self) -> None:
        if self._preview_pil is None:
            return
        w, h = self._preview_pil.size
        nw = max(1, int(round(w * self._preview_zoom)))
        nh = max(1, int(round(h * self._preview_zoom)))
        resized = self._preview_pil.resize((nw, nh), Image.Resampling.LANCZOS)
        self._preview_photo = ImageTk.PhotoImage(resized)
        self.img_canvas.delete("all")
        self.img_canvas.create_image(8, 8, anchor="nw", image=self._preview_photo)
        self.img_canvas.configure(scrollregion=(0, 0, nw + 16, nh + 16))
        self.zoom_label.config(text=f"{int(round(self._preview_zoom * 100))}%")

    def open_file(self) -> None:
        path = filedialog.askopenfilename(
            title="영수증 파일 선택",
            filetypes=[
                ("Receipt files", "*.pdf *.jpg *.jpeg *.png *.webp"),
                ("All files", "*.*"),
            ],
        )
        if not path:
            return
        self.current_file = Path(path)
        self._load_preview_image(self.current_file)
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
            # Drop the previous receipt so its edits can't be saved under the newly selected file
            self.current_receipt = None
            self.status_label.config(text=f"오류: {exc}", fg="red")
            messagebox.showerror("OCR 오류", str(exc))

    def _add_item_row(
        self,
        *,
        name: str = "",
        quantity: int = 1,
        unit_price: int | None = None,
        amount: int = 0,
        barcode: str = "",
        raw_name: str = "",
        suggested_name: str = "",
        confidence: float = 1.0,
        raw_line: str = "",
    ) -> None:
        low_thresh = self.engine.config.low_confidence_threshold if self.engine else 0.80
        auto_corrected = bool(raw_name and name and raw_name.strip() != name.strip())

        if auto_corrected:
            bg = "#E8F5E9"
        elif confidence < low_thresh:
            bg = "#FFF3CD"
        else:
            bg = "white"

        row_frame = tk.Frame(self.items_inner, pady=1)
        row_frame.pack(fill="x", padx=2)

        # The light row colours are fixed, so fix the text too: macOS dark mode would draw it white
        colors = {"bg": bg, "fg": "#111827", "insertbackground": "#111827"}
        e_name = tk.Entry(row_frame, width=26, **colors)
        e_qty = tk.Entry(row_frame, width=5, **colors)
        e_unit = tk.Entry(row_frame, width=9, **colors)
        e_amt = tk.Entry(row_frame, width=10, **colors)

        e_name.insert(0, name)
        e_qty.insert(0, str(quantity))
        e_unit.insert(0, "" if unit_price is None else str(unit_price))
        e_amt.insert(0, str(amount))

        e_name.pack(side="left", padx=2)
        e_qty.pack(side="left", padx=2)
        e_unit.pack(side="left", padx=2)
        e_amt.pack(side="left", padx=2)

        for widget in (e_qty, e_unit, e_amt):
            widget.bind("<KeyRelease>", lambda _e: self._update_live_balance())

        hint_frame = tk.Frame(row_frame, width=140)
        hint_frame.pack(side="left", padx=2)
        if suggested_name:
            def _apply_suggestion(entry: tk.Entry = e_name, sug: str = suggested_name) -> None:
                entry.delete(0, tk.END)
                entry.insert(0, sug)
                entry.config(bg="#E8F5E9")

            tk.Button(
                hint_frame,
                text=f"→ {suggested_name}",
                fg="#1D4ED8",
                command=_apply_suggestion,
            ).pack(side="left")
        elif auto_corrected:
            tk.Label(
                hint_frame,
                text=f"교정←{raw_name}",
                fg="#047857",
                font=("TkDefaultFont", 9),
            ).pack(side="left")

        row_obj = _ItemRowWidgets(
            frame=row_frame,
            e_name=e_name,
            e_qty=e_qty,
            e_unit=e_unit,
            e_amt=e_amt,
            barcode=barcode,
            raw_name=raw_name or name,
            confidence=confidence,
            raw_line=raw_line,
        )

        def _delete_row(target: _ItemRowWidgets = row_obj) -> None:
            if target in self.item_rows:
                self.item_rows.remove(target)
            target.frame.destroy()
            self._update_live_balance()

        tk.Button(row_frame, text="-", width=2, fg="#B91C1C", command=_delete_row).pack(
            side="right", padx=2
        )
        self.item_rows.append(row_obj)

    def _add_blank_item_row(self) -> None:
        self._add_item_row(name="", quantity=1, unit_price=0, amount=0)
        self._update_live_balance()

    def _update_live_balance(self) -> None:
        items_sum = 0
        for row in self.item_rows:
            amt = _parse_int_safe(row.e_amt.get())
            if amt is not None:
                items_sum += amt
        total_val = _parse_int_safe(self.meta_entries["total_amount"].get())
        if total_val is None:
            self.balance_label.config(
                text=f"품목 합계: {items_sum:,}원 | 총합계: 미입력",
                fg="#6B7280",
            )
            return
        diff = total_val - items_sum
        if diff == 0:
            self.balance_label.config(
                text=f"품목 합계: {items_sum:,}원 | 총합계: {total_val:,}원 | 차액: 0원 (일치)",
                fg="#047857",
            )
        else:
            self.balance_label.config(
                text=f"품목 합계: {items_sum:,}원 | 총합계: {total_val:,}원 | 차액: {diff:+,}원 (확인 필요)",
                fg="#B91C1C",
            )

    def _apply_merchant_suggestion(self) -> None:
        receipt = self.current_receipt
        suggestion = receipt.suggested_merchant_name if receipt else ""
        # The suggestion came from the scanned business number's stores; after the number is edited it
        # may belong to another business, so it is withdrawn instead of applied
        if suggestion and self.meta_entries["business_number"].get().strip() != receipt.business_number.strip():
            self.merchant_suggest_button.grid_remove()
            self.status_label.config(text="사업자번호가 바뀌어 DB 등록명 추천을 취소했습니다.", fg="#B45309")
            return
        if suggestion:
            entry = self.meta_entries["merchant_name"]
            entry.delete(0, tk.END)
            entry.insert(0, suggestion)
            self.merchant_suggest_button.grid_remove()

    def _populate(self, receipt: ReceiptData) -> None:
        values = {
            "merchant_name": receipt.merchant_name,
            "business_number": receipt.business_number,
            "representative": receipt.representative,
            "approval_number": receipt.approval_number,
            "transaction_date": receipt.transaction_date,
            "subtotal": "" if receipt.subtotal is None else str(receipt.subtotal),
            "tax": "" if receipt.tax is None else str(receipt.tax),
            "discount_amount": "" if receipt.discount_amount is None else str(receipt.discount_amount),
            "total_amount": "" if receipt.total_amount is None else str(receipt.total_amount),
        }
        for key, entry in self.meta_entries.items():
            entry.delete(0, tk.END)
            entry.insert(0, values[key])

        if (
            receipt.raw_merchant_name
            and receipt.merchant_name
            and receipt.raw_merchant_name.strip() != receipt.merchant_name.strip()
        ):
            self.merchant_hint_label.config(text=f"교정←{receipt.raw_merchant_name}")
        else:
            self.merchant_hint_label.config(text="")
        if receipt.suggested_merchant_name:
            self.merchant_suggest_button.config(text=f"DB 등록명: {receipt.suggested_merchant_name} (적용)")
            self.merchant_suggest_button.grid()
        else:
            self.merchant_suggest_button.grid_remove()

        for row in self.item_rows:
            row.frame.destroy()
        self.item_rows.clear()

        for item in receipt.items:
            self._add_item_row(
                name=item.name,
                quantity=item.quantity,
                unit_price=item.unit_price,
                amount=item.amount,
                barcode=item.barcode,
                raw_name=item.raw_name or item.name,
                suggested_name=item.suggested_name,
                confidence=item.confidence,
                raw_line=item.raw_line,
            )

        self._update_live_balance()

        # Populate Raw OCR viewer
        self.raw_text.delete("1.0", tk.END)
        for idx, line in enumerate(receipt.raw_lines, start=1):
            self.raw_text.insert(
                tk.END,
                f"[{idx:02d}] ({line.avg_confidence:.2f}) {line.text}\n",
            )

        val = receipt.validation
        if val and val.format_status == "reject":
            reasons = ", ".join(val.format_reasons)
            self.status_label.config(text=f"반환 — {val.format_message} ({reasons})", fg="#B91C1C")
            messagebox.showwarning("반환", f"{val.format_message}\n사유: {reasons}")
            return
        if val and val.format_status == "review":
            reasons = ", ".join(val.format_reasons)
            self.status_label.config(text=f"검수 필요 — {val.format_message} ({reasons})", fg="#B45309")
            return
        if val and val.is_balanced and not val.warnings:
            self.status_label.config(
                text=f"완료 ({len(receipt.items)}건 품목) — 검산 일치 (OK)", fg="#047857"
            )
        elif val and val.is_balanced and val.warnings:
            warn = " / ".join(val.warnings)
            self.status_label.config(
                text=f"검산 일치 ({len(receipt.items)}건 품목) — 참고: {warn}", fg="#B45309"
            )
        elif val:
            warn = " / ".join(val.warnings) if val.warnings else f"차액: {val.diff_amount:,}"
            self.status_label.config(
                text=f"검산 확인 필요 ({len(receipt.items)}건 품목) — {warn}", fg="#B91C1C"
            )

    def _collect_edited_receipt(self) -> ReceiptData:
        items: list[LineItem] = []
        for row in self.item_rows:
            name = row.e_name.get().strip()
            if not name:
                continue
            items.append(
                LineItem(
                    name=name,
                    quantity=_parse_int_safe(row.e_qty.get()) or 1,
                    unit_price=_parse_int_safe(row.e_unit.get()),
                    amount=_parse_int_safe(row.e_amt.get()) or 0,
                    barcode=row.barcode,
                    raw_name=row.raw_name,
                    confidence=row.confidence,
                    raw_line=row.raw_line,
                )
            )

        return ReceiptData(
            merchant_name=self.meta_entries["merchant_name"].get().strip(),
            raw_merchant_name=(
                self.current_receipt.raw_merchant_name if self.current_receipt else ""
            ),
            business_number=self.meta_entries["business_number"].get().strip(),
            representative=self.meta_entries["representative"].get().strip(),
            approval_number=self.meta_entries["approval_number"].get().strip(),
            transaction_date=self.meta_entries["transaction_date"].get().strip(),
            subtotal=_parse_int_safe(self.meta_entries["subtotal"].get()),
            tax=_parse_int_safe(self.meta_entries["tax"].get()),
            # Stored as a positive amount; reviewers often type a discount as -1,000
            discount_amount=_abs_or_none(_parse_int_safe(self.meta_entries["discount_amount"].get())),
            total_amount=_parse_int_safe(self.meta_entries["total_amount"].get()),
            items=items,
            validation=self.current_receipt.validation if self.current_receipt else None,
            file_hash=self.current_receipt.file_hash if self.current_receipt else "",
            image_path=self.current_receipt.image_path if self.current_receipt else "",
            duplicate_of_id=self.current_receipt.duplicate_of_id if self.current_receipt else None,
            duplicate_reason=(
                self.current_receipt.duplicate_reason if self.current_receipt else ""
            ),
        )

    def _format_save_message(self, res: SaveReceiptResult | None) -> str:
        if res is None:
            return "로컬 SQLite 사전·오타 별칭 DB 반영 완료"
        if res.is_duplicate and res.updated_existing:
            img_note = " + 누락 원본 이미지 업로드 완료" if res.image_backfilled else ""
            return f"Supabase 기존 영수증(id={res.receipt_id}) 수정 내용 반영 및 별칭 학습 완료{img_note}"
        if res.is_duplicate:
            return f"중복 영수증 감지(기존 id={res.receipt_id}) — 사전·별칭 학습 완료"
        img_note = f", 원본 이미지 보관됨({res.image_path})" if res.image_path else ""
        return f"Supabase DB 신규 저장 및 학습 완료 (id={res.receipt_id}{img_note})"

    def _checked_receipt(self, note: str) -> tuple[ReceiptData, bool]:
        """Collect the user's edits and re-run the format gate on them, so a correction can clear a
        reject (and clearing a required field cannot slip through). Returns the reclassified receipt,
        which is what gets saved and learned, and whether it is rejected (a warning is shown)."""
        edited = self._collect_edited_receipt()
        val = self.current_receipt.validation if self.current_receipt else None
        if val is None:
            return edited, False
        edited.raw_lines = self.current_receipt.raw_lines  # 간이영수증 is judged on the original OCR text
        biz = edited.business_number
        edited.validation = replace(
            val,
            business_number_valid=is_valid_korean_biz_number(biz) if biz else None,
            format_reasons=[],
        )
        refresh_balance(edited)
        classify_receipt_format(edited, image_quality_poor=val.image_quality_poor)
        if edited.validation.format_status != "reject":
            return edited, False
        reasons = ", ".join(edited.validation.format_reasons)
        messagebox.showwarning("반환", f"{edited.validation.format_message}\n사유: {reasons}\n{note}")
        return edited, True

    def confirm_to_db(self) -> None:
        """Persist human-verified typo corrections directly to DB/catalog without Excel export."""
        if self.current_receipt is None:
            messagebox.showwarning("안내", "먼저 영수증을 열어 OCR을 실행해 주세요.")
            return
        # A rejected receipt is not stored, but its store-name/item corrections are still learned
        edited, rejected = self._checked_receipt("영수증은 저장하지 않고 점포명·품목 사전과 별칭만 학습합니다.")
        engine = self._get_engine()
        fname = self.current_file.name if self.current_file else ""
        try:
            res = engine.learn(
                edited,
                source_filename=fname,
                source_file=self.current_file,
                update_if_duplicate=True,
                save_receipt=not rejected,
            )
            msg = "반환 영수증 — 영수증은 저장하지 않고 사전·별칭 학습만 완료" if rejected else self._format_save_message(res)
            self.status_label.config(text=f"DB 반영 완료 — {msg}", fg="#047857")
            messagebox.showinfo("수정 확정 완료", msg)
        except Exception as exc:
            self.status_label.config(text=f"DB 저장 오류: {exc}", fg="red")
            messagebox.showerror("DB 저장 오류", str(exc))

    def save_excel(self) -> None:
        if self.current_receipt is None:
            messagebox.showwarning("안내", "먼저 영수증을 열어 OCR을 실행해 주세요.")
            return
        edited, rejected = self._checked_receipt("반환된 영수증은 저장할 수 없습니다.")
        if rejected:
            return
        save_path = filedialog.asksaveasfilename(
            title="엑셀 저장",
            defaultextension=".xlsx",
            initialfile="receipt_settlement.xlsx",
            filetypes=[("Excel files", "*.xlsx")],
        )
        if not save_path:
            return
        export_excel([edited], output_path=save_path)
        res = None
        if self.engine is not None:
            fname = self.current_file.name if self.current_file else ""
            try:
                res = self.engine.learn(
                    edited,
                    source_filename=fname,
                    source_file=self.current_file,
                    update_if_duplicate=True,
                )
            except Exception as exc:
                messagebox.showerror("DB 저장 오류", f"엑셀은 저장되었지만 DB 반영에 실패했습니다:\n{exc}\n{save_path}")
                return
        target_msg = self._format_save_message(res)
        messagebox.showinfo("완료", f"엑셀 저장 및 {target_msg}:\n{save_path}")


if __name__ == "__main__":
    root = tk.Tk()
    ReceiptReviewApp(root)
    root.mainloop()
