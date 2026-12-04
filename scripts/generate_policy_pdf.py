#!/usr/bin/env python3
"""Generate the synthetic compliance policy PDF used by the RAG demo.

Output: data/policies/fintech_fraud_compliance_policy_2026.pdf

The document is fictional. Its thresholds are written to line up with the mock
transaction data (segments, merchant categories, channels, KYC statuses), so the
Streamlit app can retrieve a clause that really applies to the transaction on screen.
Every clause has a number (for example 3.2) so answers can cite it.

Usage:  python scripts/generate_policy_pdf.py
"""
from pathlib import Path

from fpdf import FPDF

OUT = Path(__file__).resolve().parents[1] / "data" / "policies" / "fintech_fraud_compliance_policy_2026.pdf"
TITLE = "Global Fintech Fraud Detection & Escalation Policy (v2026.1)"

# (heading, intro, [(clause number, clause title, clause text)], optional table)
SECTIONS = [
    (
        "1. Purpose and Scope",
        "This policy sets the minimum controls for detecting, reviewing and escalating suspected card fraud "
        "across all card programmes operated by the Company. It applies to every analyst, risk engineer and "
        "automated decisioning system that handles card transactions. It supports, and does not replace, "
        "local regulatory requirements.",
        [
            ("1.1", "Decision support, not a verdict",
             "Automated scores and rule hits are decision support. A transaction is confirmed as fraud only "
             "after analyst review or customer confirmation."),
            ("1.2", "Data protection",
             "Analysts work with masked card numbers by default. Clear card numbers are available only to "
             "roles approved by Governance. AI assistants may receive behavioural facts only, never names or "
             "card numbers."),
        ],
        None,
    ),
    (
        "2. Definitions",
        "The following terms are used throughout this policy.",
        [
            ("2.1", "Customer segments",
             "MASS_MARKET, AFFLUENT, PREMIUM and SMALL_BUSINESS. The segment is taken from the customer "
             "profile and is reviewed annually."),
            ("2.2", "Cross-border transaction",
             "A transaction whose transaction country differs from the customer's home country."),
            ("2.3", "Elevated-risk customer",
             "A customer with a HIGH risk rating, or with a KYC status other than VERIFIED, or with at least "
             "one previously confirmed fraudulent transaction."),
            ("2.4", "Customer average",
             "The customer's average completed transaction amount over the previous 90 days."),
        ],
        None,
    ),
    (
        "3. Cross-Border Transaction Limits",
        "Cross-border spending carries a higher fraud rate than domestic spending. The limits below apply to "
        "completed and pending cross-border transactions. A transaction above a limit is placed on hold and "
        "routed to manual review before authorisation is released.",
        [
            ("3.1", "Single-transaction limits by segment",
             "A cross-border transaction above the limit for the customer's segment requires manual review: "
             "MASS_MARKET above USD 1,500; SMALL_BUSINESS above USD 3,000; AFFLUENT and PREMIUM above USD 5,000."),
            ("3.2", "Daily cross-border aggregate",
             "When the sum of cross-border transactions in a rolling 24 hours exceeds the daily limit, every "
             "further cross-border transaction requires manual review: MASS_MARKET USD 3,000; SMALL_BUSINESS "
             "USD 7,500; AFFLUENT and PREMIUM USD 10,000."),
            ("3.3", "Heightened-risk destinations",
             "For transactions in Nigeria (NG), Russia (RU) and Brazil (BR) the limits in clauses 3.1 and 3.2 "
             "are halved for every segment. AFFLUENT and PREMIUM customers receive no exemption for these "
             "countries."),
            ("3.4", "Elevated-risk customers",
             "For an elevated-risk customer (clause 2.3) the MASS_MARKET limits apply regardless of the "
             "customer's segment."),
        ],
        [
            ["Segment", "Single txn (USD)", "Daily total (USD)", "NG / RU / BR single txn (USD)"],
            ["MASS_MARKET", "1,500", "3,000", "750"],
            ["SMALL_BUSINESS", "3,000", "7,500", "1,500"],
            ["AFFLUENT", "5,000", "10,000", "2,500"],
            ["PREMIUM", "5,000", "10,000", "2,500"],
        ],
    ),
    (
        "4. Step-Up Authentication",
        "Step-up authentication (3-D Secure challenge, biometric confirmation or one-time passcode) is a "
        "mandatory control. It is applied before authorisation, not after.",
        [
            ("4.1", "Mandatory step-up above USD 5,000",
             "Every transaction above USD 5,000 requires step-up authentication, for every segment, channel "
             "and country. No segment, tenure or relationship exemption applies. A transaction above USD 5,000 "
             "that was approved without step-up is a policy breach and must be reported to Fraud Operations."),
            ("4.2", "Lower step-up thresholds for remote channels",
             "For ONLINE and MOBILE_WALLET transactions, step-up is required above USD 2,500 for MASS_MARKET "
             "and SMALL_BUSINESS customers, and for any elevated-risk customer."),
            ("4.3", "ATM withdrawals",
             "ATM transactions above USD 1,000 outside the customer's home country require step-up."),
            ("4.4", "Failed step-up",
             "Two consecutive failed step-up attempts decline the transaction and flag the card for review "
             "under clause 7.2."),
        ],
        None,
    ),
    (
        "5. High-Risk Merchant Categories",
        "Some merchant categories are targeted by fraud rings because the goods or services are easy to "
        "resell or cash out. These categories are on the enhanced-monitoring list.",
        [
            ("5.1", "Enhanced-monitoring categories",
             "UTILITIES and ELECTRONICS are high-risk merchant categories. ECOMMERCE and TRAVEL are on the "
             "watch list and are reviewed when combined with another risk factor from this policy."),
            ("5.2", "Cross-border purchases in high-risk categories",
             "A cross-border purchase of USD 1,000 or more at a UTILITIES or ELECTRONICS merchant requires "
             "manual review, whatever the customer segment."),
            ("5.3", "Velocity in high-risk categories",
             "Three or more ELECTRONICS transactions on the same card within 24 hours, or two or more UTILITIES "
             "payments to different merchants within 24 hours, are escalated to a senior analyst."),
            ("5.4", "First purchase at a new high-risk merchant",
             "The first transaction at a new UTILITIES or ELECTRONICS merchant above USD 2,000 requires "
             "step-up authentication, even when clause 4.2 would not otherwise apply."),
        ],
        None,
    ),
    (
        "6. KYC Verification Triggers",
        "Know-Your-Customer status limits what a customer may do. Controls below apply while the status is "
        "not VERIFIED.",
        [
            ("6.1", "KYC status PENDING",
             "Transactions are capped at USD 1,000 each. Cross-border transactions are declined until "
             "verification completes."),
            ("6.2", "KYC status EXPIRED",
             "Only domestic transactions up to USD 500 are authorised. The customer is asked to renew "
             "documents within 14 days, after which the card is frozen."),
            ("6.3", "KYC status REJECTED",
             "The card is frozen immediately, within the SLA in clause 7.1, and the case is referred to "
             "Compliance. Pending transactions are held."),
            ("6.4", "HIGH risk rating",
             "A customer with a HIGH risk rating is subject to enhanced due diligence. Any transaction of at "
             "least three times the customer average (clause 2.4) requires manual review."),
            ("6.5", "Anomalous amount versus customer average",
             "A transaction of at least three times the customer average is an anomaly for every segment. "
             "Combined with a cross-border or high-risk-merchant factor, it is escalated as High priority."),
        ],
        None,
    ),
    (
        "7. Card Freeze and Response SLAs",
        "Time to contain matters more than any other control once fraud is suspected. The following service "
        "levels are measured from the moment the alert is raised.",
        [
            ("7.1", "Freeze SLA for confirmed fraud",
             "A card with confirmed fraud is frozen within 15 minutes. A card whose KYC status is REJECTED is "
             "frozen within 15 minutes."),
            ("7.2", "Freeze SLA for suspected fraud",
             "A card with a High-priority alert is frozen within 60 minutes unless an analyst records a "
             "documented reason to keep it active. Medium-priority alerts are reviewed within 24 hours."),
            ("7.3", "Analyst triage SLA",
             "Critical alerts are triaged within 30 minutes, High alerts within 4 hours and Medium alerts "
             "within 24 hours."),
            ("7.4", "Customer notification",
             "The customer is notified within 1 hour of a freeze through the preferred channel, with a "
             "callback number that is not taken from the transaction."),
            ("7.5", "Replacement card",
             "A replacement card is issued within 3 business days of a confirmed-fraud freeze."),
        ],
        [
            ["Priority", "Typical trigger", "Triage", "Card freeze"],
            ["Critical", "Confirmed fraud, REJECTED KYC", "30 min", "15 min"],
            ["High", "Over limit + high-risk factor", "4 hours", "60 min"],
            ["Medium", "Single rule hit", "24 hours", "Not required"],
        ],
    ),
    (
        "8. Escalation and Record Keeping",
        "Escalation ensures that a decision is taken by someone with the right authority.",
        [
            ("8.1", "Escalation path",
             "Analyst, then Senior Analyst, then Head of Fraud Operations, then Compliance. A step is skipped "
             "only for Critical alerts, which go to the Head of Fraud Operations immediately."),
            ("8.2", "Documentation",
             "Every manual review records the policy clause that applied, the evidence reviewed, the decision "
             "and the time taken. Records are kept for 7 years."),
            ("8.3", "Policy review",
             "This policy is reviewed every 12 months, and after any incident that breaches clause 4.1 or "
             "clause 7.1."),
        ],
        None,
    ),
]


class PolicyPDF(FPDF):
    def header(self):
        if self.page_no() == 1:
            return
        self.set_font("Helvetica", "I", 8)
        self.set_text_color(110, 110, 110)
        self.cell(0, 6, TITLE, align="L")
        self.ln(8)

    def footer(self):
        self.set_y(-14)
        self.set_font("Helvetica", "", 8)
        self.set_text_color(110, 110, 110)
        self.cell(0, 8, f"Confidential - internal use only - Page {self.page_no()} of {{nb}}", align="C")


def build() -> Path:
    pdf = PolicyPDF(format="A4")
    pdf.alias_nb_pages()
    pdf.set_auto_page_break(auto=True, margin=18)
    pdf.set_margins(20, 18, 20)
    pdf.add_page()

    # Title block
    pdf.set_font("Helvetica", "B", 20)
    pdf.set_text_color(20, 40, 80)
    pdf.multi_cell(0, 10, TITLE, new_x="LMARGIN", new_y="NEXT")
    pdf.ln(2)
    pdf.set_font("Helvetica", "", 10)
    pdf.set_text_color(60, 60, 60)
    for line in (
        "Document owner: Head of Fraud Operations",
        "Approved by: Risk Committee",
        "Effective date: 1 January 2026",
        "Version: 2026.1   |   Classification: Internal",
        "Note: this is a synthetic document created for a demonstration. It does not describe a real company.",
    ):
        pdf.cell(0, 6, line, new_x="LMARGIN", new_y="NEXT")
    pdf.ln(6)

    for heading, intro, clauses, table in SECTIONS:
        if pdf.get_y() > 235:
            pdf.add_page()
        pdf.set_font("Helvetica", "B", 14)
        pdf.set_text_color(20, 40, 80)
        pdf.multi_cell(0, 8, heading, new_x="LMARGIN", new_y="NEXT")
        pdf.set_font("Helvetica", "", 10.5)
        pdf.set_text_color(0, 0, 0)
        pdf.multi_cell(0, 5.5, intro, new_x="LMARGIN", new_y="NEXT")
        pdf.ln(2)

        for number, title, text in clauses:
            pdf.set_font("Helvetica", "B", 10.5)
            pdf.multi_cell(0, 5.5, f"{number}  {title}", new_x="LMARGIN", new_y="NEXT")
            pdf.set_font("Helvetica", "", 10.5)
            pdf.multi_cell(0, 5.5, text, new_x="LMARGIN", new_y="NEXT")
            pdf.ln(1.5)

        if table:
            pdf.ln(1)
            widths = [pdf.epw * w for w in (0.24, 0.30, 0.20, 0.26)] if len(table[0]) == 4 else None
            with pdf.table(col_widths=tuple(widths), text_align="LEFT", line_height=6) as t:
                for i, cells in enumerate(table):
                    row = t.row()
                    for c in cells:
                        pdf.set_font("Helvetica", "B" if i == 0 else "", 9.5)
                        row.cell(c)
        pdf.ln(6)

    OUT.parent.mkdir(parents=True, exist_ok=True)
    pdf.output(str(OUT))
    return OUT


if __name__ == "__main__":
    path = build()
    print(f"Wrote {path} ({path.stat().st_size:,} bytes)")
