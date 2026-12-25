import type { Page } from '@playwright/test';

export function commitLink(page: Page, subject: string) {
  return page.getByRole('row').filter({ hasText: subject }).locator('a[href*="/commit/"]');
}
