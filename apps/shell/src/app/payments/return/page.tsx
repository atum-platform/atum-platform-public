import { PaymentSupport } from '../purchase-info';

export default function PaymentReturnPage() {
  return <main className="mx-auto max-w-xl px-6 py-20 leading-7 text-[var(--ink)]">
    <h1 className="text-2xl font-semibold">Trở lại Atum / Return to Atum</h1>
    <p className="mt-4">Mở Atum và chọn kiểm tra thanh toán trong mục Protons. Số dư chỉ cập nhật sau khi thanh toán được xác nhận.</p>
    <p className="mt-3" lang="en">Open Protons in Atum and check your payment. Your balance updates after payment is verified.</p>
    <p className="mt-3 text-sm text-[var(--ink-muted)]">Nếu đã chuyển tiền, hãy kiểm tra đơn hiện có trước khi thanh toán lại. / If you already transferred money, check your existing order before paying again.</p>
    <p className="mt-3 text-sm"><a className="underline underline-offset-4" href="/payments/protons">Thông tin mua Protons / Proton purchase terms</a></p>
    <PaymentSupport />
  </main>;
}
