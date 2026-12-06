import { test, expect } from '@playwright/test'
import * as path from 'path'
import * as fs from 'fs'

const screenshotsDir = path.resolve(process.cwd(), 'docs/SCREENSHOTS')
if (!fs.existsSync(screenshotsDir)) {
  fs.mkdirSync(screenshotsDir, { recursive: true })
}

const VIEWPORTS = [
  { name: '360', width: 360, height: 800, expectDrawerToggle: true },
  { name: '390', width: 390, height: 844, expectDrawerToggle: true },
  { name: '768', width: 768, height: 1024, expectDrawerToggle: false },
]

test.describe('Phase 3 Responsive Layout Verification', () => {
  for (const vp of VIEWPORTS) {
    test(`No horizontal overflow at ${vp.width}px across shell routes`, async ({ page }) => {
      await page.setViewportSize({ width: vp.width, height: vp.height })

      for (const route of ['/', '/login', '/resources']) {
        await page.goto(route)
        await page.waitForLoadState('domcontentloaded')
        await expect(page.locator('[data-testid="app-header"]')).toBeVisible()

        const overflowCheck = await page.evaluate(() => ({
          scrollWidth: document.documentElement.scrollWidth,
          innerWidth: window.innerWidth,
        }))

        expect(overflowCheck.scrollWidth).toBeLessThanOrEqual(overflowCheck.innerWidth)
      }

      // Verify hamburger drawer below md (360px & 390px) and desktop sidebar at 768px
      await page.goto('/')
      const toggle = page.locator('[data-testid="mobile-menu-toggle"]')
      if (vp.expectDrawerToggle) {
        await expect(toggle).toBeVisible()
        await toggle.click()
        await expect(page.locator('[data-testid="mobile-drawer"]')).toBeVisible()
        await page.screenshot({
          path: path.join(screenshotsDir, `mobile-${vp.name}-drawer.png`),
        })
        await page.locator('[data-testid="mobile-drawer-close"]').click()
        await expect(page.locator('[data-testid="mobile-drawer"]')).not.toBeVisible()
      } else {
        await expect(toggle).not.toBeVisible()
        await expect(page.locator('[data-testid="app-sidebar"]')).toBeVisible()
      }

      await page.screenshot({
        path: path.join(screenshotsDir, `responsive-${vp.name}.png`),
      })
    })
  }
})
