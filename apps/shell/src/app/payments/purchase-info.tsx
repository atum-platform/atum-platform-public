import { COMPANY, PRIVACY_URL, SUPPORT_EMAIL, TERMS_URL } from '@/lib/legal';

// Display-only: the purchase-terms version published on /payments/protons
// (data-terms-version). Matrix top-ups (0164) do not stamp it on orders; the
// retired legacy desktop checkout that did
// (proton_commercial_settings.terms_version) is archived in
// docs/archive/legacy-desktop-checkout.
export const PROTON_TERMS_VERSION = 'protons-2026-10-07';
export const PROTON_SELLER = COMPANY.nameEn;
export const PROTON_SELLER_VI = COMPANY.nameVi;
export const PROTON_SUPPORT_EMAIL = SUPPORT_EMAIL;

const sep = ' · ';
const link = 'underline underline-offset-4';

/** The standard company footer (VI, then EN) for the payment pages. */
export function PaymentSupport() {
  const support = <a className={link} href={`mailto:${PROTON_SUPPORT_EMAIL}`}>{PROTON_SUPPORT_EMAIL}</a>;
  return <footer className="mt-10 space-y-1 border-t border-[var(--line)] pt-5 text-xs leading-5 text-[var(--ink-muted)]">
    <p lang="vi">{PROTON_SELLER_VI}{sep}Mã số doanh nghiệp: {COMPANY.enterpriseCode}{sep}Địa chỉ trụ sở: {COMPANY.addressVi}</p>
    <p lang="vi">{COMPANY.registrationVi}{sep}{support}{sep}<a className={link} href={TERMS_URL}>Điều khoản</a>{sep}<a className={link} href={PRIVACY_URL}>Quyền riêng tư</a>{sep}© 2026 Atum</p>
    <p lang="en" className="pt-2">{PROTON_SELLER}{sep}Enterprise code {COMPANY.enterpriseCode}{sep}{COMPANY.addressEn}</p>
    <p lang="en">{COMPANY.registrationEn}{sep}{support}{sep}<a className={link} href={TERMS_URL}>Terms</a>{sep}<a className={link} href={PRIVACY_URL}>Privacy</a>{sep}© 2026 Atum</p>
  </footer>;
}
