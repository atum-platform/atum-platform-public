// @vitest-environment node
import { renderToStaticMarkup } from 'react-dom/server';
import { describe, expect, it } from 'vitest';

import ProtonPurchasePage from './page';
import PaymentReturnPage from '../return/page';
import { PROTON_TERMS_VERSION } from '../purchase-info';

describe('public Proton purchase page', () => {
  const html = renderToStaticMarkup(<ProtonPurchasePage />);
  const text = html.replace(/<[^>]+>/g, ' ');

  // The two price sections (VI "Giá", EN "Prices"); the refund terms elsewhere
  // name bonus Protons in general, but the pack list never splits them out.
  const priceSections = [...html.matchAll(/<section><h[23][^>]*>(?:Giá|Prices)<\/h[23]>[\s\S]*?<\/section>/gu)]
    .map((match) => match[0].replace(/<[^>]+>/g, ' '));

  it('lists pack prices without a purchased/bonus split that reveals what a Proton costs', () => {
    expect(priceSections).toHaveLength(2);
    for (const prices of priceSections) {
      expect(prices).not.toMatch(/tặng|thưởng|bonus|ưu đãi ra mắt|launch promotion|Protons mua|purchased \+/iu);
    }
    expect(text).not.toMatch(/95[.,]000 Protons|395[.,]000 Protons|105[.,]000/u);
  });

  it('describes today\'s checkout and store, under the current terms version', () => {
    expect(html).toContain(`data-terms-version="${PROTON_TERMS_VERSION}"`);
    expect(text).toMatch(/mã QR chuyển khoản hiện ngay trong gói/u);
    expect(text).toMatch(/bank-transfer QR code appears right in the pack/u);
    expect(text).toMatch(/mua kỹ năng và thú cưng trong mục Khám phá/u);
    expect(text).toMatch(/buy skills and pets in Atum(?:'|&#x27;)s Discover/u);
    expect(text).not.toMatch(/chưa được mở trong đợt ra mắt|not available in this launch|mở PayOS để thanh toán|open PayOS for bank-transfer/iu);
  });

  it('positions the bigger pack as savings against the small pack, in both languages', () => {
    expect(text).toMatch(/500\.000 Protons\s*: 395\.000 VND, tiết kiệm 17%/u);
    expect(text).toMatch(/500,000 Protons\s*: 395,000 VND, 17% less/u);
    expect(text).toMatch(/100\.000 Protons\s*: 95\.000 VND/u);
  });

  it('states the refund policy of the Terms of Service, in both languages', () => {
    expect(text).toMatch(/Trong 14 ngày kể từ khi nạp/u);
    expect(text).toMatch(/Within 14 days of a top-up/u);
    expect(text).toMatch(/hoàn lại toàn bộ khoản tiền/u);
    expect(text).toMatch(/refund the full amount/u);
    expect(text).toMatch(/72 giờ/u);
    expect(text).toMatch(/72 hours/u);
    expect(text).not.toMatch(/not automatic or guaranteed|Không có hoàn tiền tự động/iu);
    expect(html).toContain('href="https://www.atumplatform.com/terms"');
  });
});

describe('payment pages company footer', () => {
  for (const [name, Page] of [['purchase terms', ProtonPurchasePage], ['PayOS return', PaymentReturnPage]] as const) {
    it(`names the registered seller and role contacts on the ${name} page`, () => {
      const html = renderToStaticMarkup(<Page />);
      expect(html).toContain('CÔNG TY TNHH ANKA VENTURES VIETNAM');
      expect(html).toContain('Anka Ventures Vietnam Company Limited');
      expect(html).toContain('0110665173');
      expect(html).toContain('href="mailto:support@atumplatform.com"');
      expect(html).toContain('href="https://www.atumplatform.com/terms"');
      expect(html).toContain('href="https://www.atumplatform.com/privacy"');
      expect(html).not.toMatch(/LLC|@anka\.vc|@gmail\.com/u);
    });
  }
});
