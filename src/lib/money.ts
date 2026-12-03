// Money helpers. Postgres numeric arrives from PostgREST as number or string.

type Numeric = number | string | null | undefined;

const toNumber = (v: Numeric) => (v == null || v === "" ? 0 : Number(v));

/** ₹2,14,500.00 — for the web UI. */
export function formatCurrency(value: Numeric, currency = "INR") {
  return new Intl.NumberFormat("en-IN", { style: "currency", currency }).format(toNumber(value));
}

/** 2,14,500.00 — for PDFs (the built-in PDF fonts have no ₹ glyph). */
export function formatAmount(value: Numeric) {
  return new Intl.NumberFormat("en-IN", { minimumFractionDigits: 2, maximumFractionDigits: 2 }).format(
    toNumber(value),
  );
}

const ONES = [
  "", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine", "Ten",
  "Eleven", "Twelve", "Thirteen", "Fourteen", "Fifteen", "Sixteen", "Seventeen", "Eighteen", "Nineteen",
];
const TENS = ["", "", "Twenty", "Thirty", "Forty", "Fifty", "Sixty", "Seventy", "Eighty", "Ninety"];

function belowHundred(n: number) {
  return n < 20 ? ONES[n] : `${TENS[Math.floor(n / 10)]}${n % 10 ? " " + ONES[n % 10] : ""}`;
}

function belowThousand(n: number) {
  const h = Math.floor(n / 100);
  const r = n % 100;
  return [h ? `${ONES[h]} Hundred` : "", r ? belowHundred(r) : ""].filter(Boolean).join(" ");
}

/** Indian numbering in words: 214500.5 -> "Rupees Two Lakh Fourteen Thousand Five Hundred and Fifty Paise Only" */
export function amountInWords(value: Numeric) {
  const total = Math.round(toNumber(value) * 100);
  let rupees = Math.floor(total / 100);
  const paise = total % 100;

  const parts: string[] = [];
  const units: [number, string][] = [
    [10_000_000, "Crore"],
    [100_000, "Lakh"],
    [1_000, "Thousand"],
  ];
  for (const [size, label] of units) {
    const q = Math.floor(rupees / size);
    if (q) {
      parts.push(`${size === 10_000_000 ? amountInWordsInt(q) : belowHundred(q)} ${label}`);
      rupees %= size;
    }
  }
  if (rupees) parts.push(belowThousand(rupees));

  const r = parts.length ? parts.join(" ") : "Zero";
  return `Rupees ${r}${paise ? ` and ${belowHundred(paise)} Paise` : ""} Only`;
}

function amountInWordsInt(n: number): string {
  // crores can exceed 99 (e.g. 150 crore)
  return amountInWords(n).replace(/^Rupees /, "").replace(/ Only$/, "");
}
