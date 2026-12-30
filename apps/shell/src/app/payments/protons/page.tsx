import type { Metadata } from 'next';
import { TERMS_URL } from '@/lib/legal';
import { PaymentSupport, PROTON_TERMS_VERSION } from '../purchase-info';

export const metadata: Metadata = { title: 'Mua Protons · Atum', description: 'Giá Protons, cách thanh toán và hỗ trợ mua hàng Atum.' };

export default function ProtonPurchasePage() {
  return <main className="mx-auto max-w-2xl px-6 py-12 text-[var(--ink)] sm:py-20" data-terms-version={PROTON_TERMS_VERSION}>
    <a href="#english" lang="en" className="text-sm underline underline-offset-4">English below</a>
    <article lang="vi" className="mt-6 space-y-6 leading-7">
      <header>
        <p className="text-sm text-[var(--ink-muted)]">Atum · Có hiệu lực từ 07/10/2026</p>
        <h1 className="mt-2 text-3xl font-semibold tracking-tight">Mua Protons</h1>
        <p className="mt-3">Nạp một lần, sử dụng theo nhu cầu. Không phải gói đăng ký và không tự động gia hạn.</p>
        <p className="mt-3">Các điều khoản này là một phần của <a className="underline underline-offset-4" href={TERMS_URL}>Điều khoản sử dụng Atum</a>.</p>
      </header>
      <section>
        <h2 className="text-lg font-semibold">Giá</h2>
        <ul className="mt-2 list-disc space-y-2 pl-5">
          <li><strong>100.000 Protons</strong>: 95.000 VND.</li>
          <li><strong>500.000 Protons</strong>: 395.000 VND, tiết kiệm 17% so với mua các gói 100.000 Protons.</li>
        </ul>
        <p className="mt-3">Giá và số Protons của đơn được hiển thị trước khi thanh toán; thay đổi giá sau này không làm thay đổi đơn đã tạo.</p>
      </section>
      <section>
        <h2 className="text-lg font-semibold">Protons được sử dụng như thế nào?</h2>
        <p className="mt-2">Protons là tín dụng dịch vụ của tài khoản, không phải tiền gửi hoặc tiền có thể chuyển cho người khác hay rút về ngân hàng.</p>
        <p className="mt-3">Protons dùng cho AI trong Atum. Mức sử dụng phụ thuộc vào mô hình và tác vụ; số dư được cập nhật sau mỗi lượt dùng.</p>
        <p className="mt-3">Một phần số dư có thể được tạm giữ trong khi AI xử lý; đây chưa phải khoản đã trừ. Mục Protons trong Atum hiển thị số dư khả dụng, phần tạm giữ và các khoản sử dụng gần đây. </p>
        <p className="mt-3">Protons cũng dùng để mua kỹ năng và thú cưng trong mục Khám phá của Atum; giá được hiển thị trước khi mua. Chưa thể mua agent.</p>
      </section>
      <section>
        <h2 className="text-lg font-semibold">Thanh toán và nhận Protons</h2>
        <p className="mt-2">Chọn gói trong Atum và bấm Mua: mã QR chuyển khoản hiện ngay trong gói, kèm số tiền, ngân hàng, số tài khoản, chủ tài khoản và nội dung chuyển khoản. Quét mã bằng ứng dụng ngân hàng hoặc chuyển khoản theo đúng các thông tin đó; bạn cũng có thể mở trang thanh toán PayOS. Chuyển đúng số tiền và nội dung để thanh toán được ghi nhận tự động. Thanh toán bằng thẻ chưa được hỗ trợ.</p>
        <p className="mt-3">Protons được cộng vào tài khoản tạo đơn sau khi Atum xác minh thanh toán. Atum tự kiểm tra trong khi mã QR đang mở, và bạn có thể tải lại trạng thái thanh toán bất cứ lúc nào. Trang chuyển về từ PayOS không tự xác nhận thanh toán thành công. Mã QR hết hạn sau 30 phút; nếu bạn đã chuyển khoản, đừng thanh toán lại — kiểm tra lại đơn hiện có trước khi trả tiền lần nữa.</p>
      </section>
      <section>
        <h2 className="text-lg font-semibold">Thanh toán lỗi và hoàn tiền</h2>
        <ul className="mt-2 list-disc space-y-2 pl-5">
          <li><strong>Thanh toán lỗi hoặc trùng.</strong> Nếu bạn đã chuyển tiền nhưng không nhận được Protons, chuyển trùng, hoặc khoản chuyển không khớp với đơn nào, tùy bạn chọn, chúng tôi cộng đúng số Protons hoặc hoàn lại toàn bộ khoản tiền.</li>
          <li><strong>Trong 14 ngày kể từ khi nạp.</strong> Bạn có thể yêu cầu hoàn tiền cho số Protons đã mua trong lần nạp đó mà chưa sử dụng, với mức 1 đồng cho mỗi Proton. Protons thưởng kèm lần nạp đó sẽ bị thu hồi; phần Protons thưởng đã dùng được trừ vào số tiền hoàn, cũng với mức 1 đồng mỗi Proton.</li>
          <li><strong>Lỗi kỹ thuật của chúng tôi.</strong> Nếu lỗi phía chúng tôi khiến Protons bị trừ cho một yêu cầu không hoàn thành, chúng tôi trả lại số Protons đó.</li>
          <li><strong>Các trường hợp khác.</strong> Protons đã mua không được hoàn tiền, trừ khi pháp luật yêu cầu, hoặc khi chúng tôi đóng tài khoản của bạn không có lý do chính đáng hay ngừng cung cấp Atum (Mục 12 Điều khoản sử dụng).</li>
        </ul>
        <p className="mt-3">Protons thưởng kèm gói nạp là khuyến mại: được dùng trước Protons đã mua, có thể chỉ dùng cho một số mục đích như mô hình Mặc định, và không có giá trị hoàn tiền.</p>
        <p className="mt-3">Để yêu cầu, email địa chỉ hỗ trợ bên dưới kèm mã đơn và chứng từ chuyển khoản. Không bao giờ gửi mật khẩu, mã OTP hay thông tin đăng nhập ngân hàng. Chúng tôi phản hồi trong vòng 72 giờ và chuyển tiền hoàn về tài khoản ngân hàng đã thanh toán trong vòng 10 ngày làm việc kể từ khi xác nhận yêu cầu hợp lệ. Các quyền được pháp luật bảo vệ không bị hạn chế bởi thông tin này.</p>
      </section>
    </article>
    <article id="english" lang="en" className="mt-12 space-y-6 border-t border-[var(--line)] pt-10 leading-7">
      <header>
        <p className="text-sm text-[var(--ink-muted)]">Effective October 7, 2026</p>
        <h2 className="mt-2 text-2xl font-semibold tracking-tight">Proton purchase terms</h2>
        <p className="mt-3">One-time top-ups for Atum usage. No subscription or automatic renewal.</p>
        <p className="mt-3">These terms form part of the <a className="underline underline-offset-4" href={TERMS_URL}>Atum Terms of Service</a>. The Vietnamese text governs.</p>
      </header>
      <section>
        <h3 className="text-lg font-semibold">Prices</h3>
        <ul className="mt-2 list-disc space-y-2 pl-5">
          <li><strong>100,000 Protons</strong>: 95,000 VND.</li>
          <li><strong>500,000 Protons</strong>: 395,000 VND, 17% less than buying 100,000-Proton packs.</li>
        </ul>
        <p className="mt-3">Your order shows its price and credits before payment; later price changes do not change an existing order.</p>
      </section>
      <section>
        <h3 className="text-lg font-semibold">Using Protons</h3>
        <p className="mt-2">Protons are account service credits, not a bank deposit, transferable money or a cash-out balance.</p>
        <p className="mt-3">Protons cover AI use in Atum. Usage varies by model and task; your balance updates as you use it.</p>
        <p className="mt-3">An AI request may temporarily reserve part of your balance before settling its actual charge. The Protons section in Atum shows available credits, reservations and recent charges. </p>
        <p className="mt-3">Protons also buy skills and pets in Atum&apos;s Discover; the price is shown before you buy. Agents are not yet available.</p>
      </section>
      <section>
        <h3 className="text-lg font-semibold">Payment and delivery</h3>
        <p className="mt-2">Choose a pack in Atum and press Buy: a bank-transfer QR code appears right in the pack, with the amount, bank, account number, account holder and transfer reference. Scan it in your banking app or transfer using exactly those details; you can also open the PayOS payment page. Transfer the exact amount and reference so the payment is recognised automatically. Card payments are not yet supported.</p>
        <p className="mt-3">Credits go to the account that created the order after Atum verifies payment. Atum checks automatically while the QR code is open, and you can refresh the payment status at any time. The browser return page alone does not confirm success. The QR code expires after 30 minutes; if you already transferred, do not pay again — check the existing order first.</p>
      </section>
      <section>
        <h3 className="text-lg font-semibold">Payment problems and refunds</h3>
        <ul className="mt-2 list-disc space-y-2 pl-5">
          <li><strong>Failed or duplicate payments.</strong> If a transfer didn&apos;t credit Protons, was a duplicate, or doesn&apos;t match any order, then at your choice we credit the right Protons or refund the full amount.</li>
          <li><strong>Within 14 days of a top-up.</strong> You can ask for a refund of the purchased Protons from that top-up that you haven&apos;t used, at 1 đồng per Proton. The bonus Protons from that top-up are removed, and any bonus you have already used is deducted from the refund, also at 1 đồng per Proton.</li>
          <li><strong>Our technical fault.</strong> If a fault on our side charges Protons for a request that didn&apos;t complete, we give those Protons back.</li>
          <li><strong>Other cases.</strong> Purchased Protons are not refundable, except where the law requires it, or if we close your account without good reason or stop offering Atum (section 12 of the Terms of Service).</li>
        </ul>
        <p className="mt-3">Bonus Protons that come with a top-up are promotional: they are used before Protons you bought, may work only for some uses such as the Default model, and have no refund value.</p>
        <p className="mt-3">To ask, email support below with your order code and transfer receipt. Never send passwords, one-time codes or bank login details. We reply within 72 hours and pay refunds to the bank account the payment came from within 10 working days of confirming the request is valid. Nothing here limits rights protected by applicable law.</p>
      </section>
    </article>
    <PaymentSupport />
  </main>;
}
