// Settlement PDFs (report, handover, bank, evidence). One fixed template: the data arrives as ONE JSON string in
// sys.inputs.data and is only ever shown as text (`#x` of a string is content, never markup or code), so nothing a
// user typed can reach the Typst parser. Money and dates arrive already formatted. See engine/settlement_pdf.py.
#let d = json(bytes(sys.inputs.data))

#let ink = luma(30)
#let line-color = luma(120)
#let head-fill = luma(235)

#set document(title: d.title)
#set text(font: "Noto Sans KR", size: 9pt, lang: "ko", fill: ink)
#set par(leading: 0.5em)
#set page(
  paper: "a4",
  margin: if d.kind == "evidence" { (x: 10mm, top: 18mm, bottom: 14mm) } else { (x: 15mm, top: 20mm, bottom: 18mm) },
  header: context {
    if counter(page).get().first() > 1 [
      #set text(size: 7.5pt, fill: luma(90))
      #d.org · #d.title #h(1fr) #d.subtitle
      #v(-0.4em)
      #line(length: 100%, stroke: 0.4pt + line-color)
    ]
  },
  footer: context [
    #set text(size: 8pt, fill: luma(90))
    #h(1fr) #counter(page).display("1 / 1", both: true) #h(1fr)
  ],
)

#let cell-table(columns, aligns, header, rows, size: 8pt) = {
  set text(size: size)
  table(
    columns: columns,
    align: aligns,
    stroke: 0.4pt + line-color,
    inset: (x: 3pt, y: 3pt),
    fill: (_, y) => if y == 0 { head-fill },
    table.header(..header.map(h => strong(h)), repeat: true),
    ..rows.flatten().map(c => [#c]),
  )
}

#let title-block() = [
  #align(center)[
    #text(size: 17pt, weight: "bold")[#d.title]
    #v(2pt)
    #text(size: 10pt)[#d.org#if d.year != "" [ · #d.year]#if d.cabinet != "" [ · #d.cabinet]]
    #v(1pt)
    #text(size: 9pt, fill: luma(80))[#d.subtitle]
  ]
  #v(6pt)
]

#let section(name) = [
  #v(8pt)
  #text(size: 10.5pt, weight: "bold")[#name]
  #v(3pt)
]

#let sign-boxes(signers) = {
  if signers.len() > 0 {
    section("결재")
    let n = signers.len()
    block(breakable: false, table(
      columns: range(n).map(_ => 1fr),
      align: center + horizon,
      stroke: 0.5pt + line-color,
      inset: 4pt,
      ..signers.map(s => text(size: 8.5pt, weight: "bold")[#s.title]),
      ..signers.map(s => block(height: 24pt, align(center + horizon)[#s.name #if s.at != "" [\ #text(size: 7pt, fill: luma(90))[#s.at]]])),
    ))
  }
}

#let pairs(items, cols: 2) = {
  table(
    columns: range(cols).map(_ => (24%, 1fr)).flatten().slice(0, cols * 2),
    align: (left, right),
    stroke: 0.4pt + line-color,
    inset: 4pt,
    fill: (x, _) => if calc.even(x) { head-fill },
    ..items.map(i => (strong(i.label), i.value)).flatten(),
  )
}

#let foot-note(text-) = if text- != "" [
  #v(6pt)
  #text(size: 7.5pt, fill: luma(80))[#text-]
]

// ---------------------------------------------------------------------------------------------------------------

#if d.kind == "report" [
  #title-block()
  #pairs(d.summary, cols: 2)
  #section("수입 항목별 합계")
  #if d.income_cats.len() == 0 [없음] else [
    #cell-table((1fr, 14%, 22%), (left, right, right), ("항목", "건수", "금액"), d.income_cats.map(c => (c.name, c.count, c.total)))
  ]
  #section("지출 항목별 합계")
  #if d.expense_cats.len() == 0 [없음] else [
    #cell-table((1fr, 14%, 22%), (left, right, right), ("항목", "건수", "금액"), d.expense_cats.map(c => (c.name, c.count, c.total)))
  ]
  #if d.events.len() > 0 [
    #section("행사별 합계")
    #cell-table((1fr, 10%, 20%, 20%, 20%), (left, right, right, right, right), ("행사", "건수", "수입", "지출", "차액"), d.events.map(e => (e.name, e.count, e.income, e.expense, e.net)))
  ]
  #if d.cohorts.len() > 0 [
    #section("입학년도별 학생회비 현황")
    #cell-table(
      (1fr, 14%, 10%, 10%, 14%, 14%, 14%, 14%),
      (left, right, right, right, right, right, right, right),
      ("입학년도", "회비", "대상", "완납", "납부", "환불", "순수납", "미수금"),
      d.cohorts.map(c => (c.cohort, c.due, c.target, c.paid_up, c.paid, c.refunded, c.net, c.outstanding)),
    )
  ]
  #if d.refunds.len() > 0 [
    #section("환불 내역")
    #cell-table(
      (14%, 12%, 12%, 1fr, 16%, 16%),
      (left, left, left, left, right, right),
      ("날짜", "학번", "이름", "사유", "계산 금액", "지급 금액"),
      d.refunds.map(r => (r.date, r.student_no, r.name, r.reason, r.calculated, r.amount)),
    )
  ]
  #section("거래 내역")
  #if d.rows.len() == 0 [이 기간에는 거래가 없습니다.] else if d.internal [
    #cell-table(
      (4%, 9%, 9%, 9%, 11%, 1fr, 9%, 8%, 8%, 9%),
      (right, left, left, left, left, left, left, right, right, right),
      ("번호", "날짜", "항목", "행사", "거래처", "적요", "메모", "수입", "지출", "잔액"),
      d.rows.map(r => (r.no, r.date, r.category, r.event, r.counterparty, r.summary, r.memo, r.income, r.expense, r.balance)),
      size: 6.5pt,
    )
  ] else [
    #cell-table(
      (5%, 11%, 11%, 10%, 12%, 1fr, 10%, 10%, 11%),
      (right, left, left, left, left, left, right, right, right),
      ("번호", "날짜", "항목", "행사", "거래처", "적요", "수입", "지출", "잔액"),
      d.rows.map(r => (r.no, r.date, r.category, r.event, r.counterparty, r.summary, r.income, r.expense, r.balance)),
      size: 7pt,
    )
  ]
  #foot-note(d.note)
  #sign-boxes(d.signers)
]

#if d.kind == "handover" [
  #title-block()
  #if d.draft [
    #align(center, block(stroke: 0.8pt + luma(60), inset: 5pt, text(weight: "bold")[아직 확정되지 않은 마감 요청입니다 (확정 전 문서)]))
    #v(4pt)
  ]
  #pairs(d.items, cols: 1)
  #section("마감 메모")
  #block(width: 100%, stroke: 0.4pt + line-color, inset: 6pt, if d.note == "" [없음] else [#d.note])
  #foot-note(d.footnote)
  #sign-boxes(d.signers)
]

#if d.kind == "bank" [
  #title-block()
  #pairs(d.summary, cols: 2)
  #section("대조 내역")
  #if d.rows.len() == 0 [이 기간에는 은행 거래가 없습니다.] else [
    #if d.with_counterparty [
      #cell-table(
        (16%, 9%, 1fr, 11%, 11%, 12%, 12%),
        (left, left, left, right, right, right, left),
        ("일시", "적요", "보낸분/받는분", "입금", "출금", "잔액", "상태"),
        d.rows.map(r => (r.at, r.type, r.counterparty, r.in_amount, r.out_amount, r.balance, r.status)),
        size: 7pt,
      )
    ] else [
      #cell-table(
        (20%, 1fr, 14%, 14%, 15%, 14%),
        (left, left, right, right, right, left),
        ("일시", "적요", "입금", "출금", "잔액", "상태"),
        d.rows.map(r => (r.at, r.type, r.in_amount, r.out_amount, r.balance, r.status)),
        size: 7.5pt,
      )
    ]
  ]
  #foot-note(d.note)
  #sign-boxes(d.signers)
]

#if d.kind == "evidence" [
  #let cells = d.cells
  #if cells.len() == 0 [
    #title-block()
    이 기간에는 붙일 증빙 사진이 없습니다.
  ] else [
    #let pages = cells.chunks(4)
    #for (i, chunk) in pages.enumerate() [
      #if i > 0 { pagebreak() }
      #if i == 0 { title-block() }
      #grid(
        columns: (1fr, 1fr),
        rows: (if i == 0 { 112mm } else { 124mm }, if i == 0 { 112mm } else { 124mm }),
        gutter: 3mm,
        ..chunk.map(c => block(
          width: 100%,
          height: 100%,
          stroke: 0.5pt + line-color,
          inset: 3mm,
          // the header takes the room it needs, the photo the rest of the cell: a long name cannot push it out
          grid(
            columns: (1fr,),
            rows: (auto, 1fr),
            row-gutter: 2mm,
            [
              #set text(size: 8pt)
              #strong[No. #c.no] · #c.date · #strong[#c.amount]
              #linebreak()
              #c.name
            ],
            // c.img is a file name the server made (p1.jpg, ...) inside the compile folder; see render_pdf()
            align(center + horizon, image(c.img, width: 100%, height: 100%, fit: "contain")),
          ),
        )),
      )
    ]
  ]
  #if d.pdfs.len() > 0 [
    #pagebreak()
    #section("PDF 증빙 (사진으로 붙이지 않음)")
    #cell-table((6%, 16%, 1fr, 18%), (right, left, left, right), ("번호", "거래일", "적요", "금액"), d.pdfs.map(p => (p.no, p.date, p.name, p.amount)))
  ]
  #if d.missing.len() > 0 [
    #section("증빙이 없거나 읽지 못한 건")
    #cell-table((6%, 16%, 1fr, 18%, 20%), (right, left, left, right, left), ("번호", "거래일", "적요", "금액", "사유"), d.missing.map(p => (p.no, p.date, p.name, p.amount, p.reason)))
  ]
  #foot-note(d.note)
]
