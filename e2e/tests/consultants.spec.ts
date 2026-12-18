import { type APIRequestContext, expect, test } from '@playwright/test'
import { CONSULTANT, OPERATOR, OWNER, PRIMARY_TENANT } from '../fixtures/accounts'
import { signInAsOperator } from '../fixtures/session'

/**
 * Who serves whom, as an operator sees it (ADR-0028): the operators, a
 * consultant assigned on a client's page, shown in the lists, and removed.
 */
const managerUrl = process.env.E2E_MANAGER_URL ?? 'https://manager.open-enu-go.localhost'

/** The last mail to an address, read from mailpit beside the stack. */
async function mailTo(request: APIRequestContext, to: string): Promise<{ Subject: string, Text: string }> {
  const mailpit = managerUrl.replace('://manager.', '://mail.')
  let id = ''
  await expect.poll(async () => {
    const found = await (await request.get(`${mailpit}/api/v1/search?query=${encodeURIComponent(`to:"${to}"`)}`)).json()
    id = found.messages?.[0]?.ID ?? ''
    return id
  }).not.toBe('')
  return (await request.get(`${mailpit}/api/v1/message/${id}`)).json()
}

test('an operator assigns a consultant to a client, sees it in the lists, and removes it', async ({ browser }) => {
  const context = await browser.newContext({ ignoreHTTPSErrors: true })
  const page = await context.newPage()
  page.on('dialog', dialog => dialog.accept())

  const addPerson = async (email: string, role: string) => {
    await page.getByTestId('member-email').fill(email)
    await page.getByTestId('member-role-select').selectOption(role)
    await page.getByTestId('member-add').click()
  }

  await signInAsOperator(page, managerUrl, OPERATOR.email, OPERATOR.password)

  // By the menu: an operator's session is in memory, and a reload ends it.
  await page.locator('a[href="/operators"]').click()
  await expect(page.getByTestId('operator-email').filter({ hasText: OPERATOR.email })).toHaveCount(1)

  await page.locator('a[href="/"]').first().click()
  await page.getByRole('link', { name: PRIMARY_TENANT.name }).first().click()
  await addPerson(CONSULTANT.email, 'consultant')
  await expect(page.getByTestId('consultant-remove')).toHaveCount(1)
  await expect(page.getByTestId('member-role').filter({ hasText: /consultant|konsultant/i })).toHaveCount(1)

  // The owner of the workspace itself is refused, and says why.
  await addPerson(OWNER.email, 'consultant')
  await expect(page.getByTestId('toast').last()).toContainText(/owner|właściciel/i)

  await page.locator('a[href="/consultants"]').click()
  await expect(page.getByRole('row').filter({ hasText: CONSULTANT.email })).toContainText(PRIMARY_TENANT.name)

  await page.locator('a[href="/"]').first().click()
  await expect(page.getByRole('row').filter({ hasText: PRIMARY_TENANT.name }).getByTestId('tenant-consultants'))
    .not.toHaveText(/^(None|Brak)$/)

  // Back to how it was found.
  await page.getByRole('link', { name: PRIMARY_TENANT.name }).first().click()
  await page.getByTestId('consultant-remove').click()
  await expect(page.getByTestId('consultant-remove')).toHaveCount(0)

  await context.close()
})

test('an operator opens a client and a new person sets their own password from the link', async ({ browser }) => {
  const stamp = Date.now()
  const email = `nowy-${stamp}@example.test`
  const chosen = 'a-password-they-chose'
  const context = await browser.newContext({ ignoreHTTPSErrors: true })
  const page = await context.newPage()

  await signInAsOperator(page, managerUrl, OPERATOR.email, OPERATOR.password)
  await page.getByTestId('tenant-name').fill(`Żółć ${stamp}`)
  await expect(page.getByTestId('tenant-slug')).toHaveValue(`zolc-${stamp}`)
  await page.getByTestId('tenant-create').click()

  await page.getByTestId('member-email').fill(email)
  await page.getByTestId('member-name').fill('Nowa Osoba')
  await page.getByTestId('member-add').click()

  // The operator sees that it went, never what it says: the link is the person's.
  await expect(page.getByText(/link to set a password|linkiem do ustawienia hasła/).first()).toBeVisible()
  await expect(page.locator('body')).not.toContainText('/reset-password')
  const mail = await mailTo(context.request, email)
  expect(mail.Subject).toContain(`Żółć ${stamp}`)
  const first = /https:\S+reset-password\?token=\S+/.exec(mail.Text)?.[0] ?? ''
  expect(first).not.toBe('')

  // A new link goes out, and it is that one which works.
  page.on('dialog', dialog => dialog.accept())
  await page.getByTestId('member-resend').click()
  let link = first
  await expect.poll(async () => {
    link = /https:\S+reset-password\?token=\S+/.exec((await mailTo(context.request, email)).Text)?.[0] ?? first
    return link
  }).not.toBe(first)

  const person = await (await browser.newContext({ ignoreHTTPSErrors: true })).newPage()
  await person.goto(link)
  await person.locator('input[type="password"]').fill(chosen)
  await person.locator('button[type="submit"]').click()
  await expect(person).toHaveURL(/\/login/)
  await person.getByTestId('login-email').fill(email)
  await person.getByTestId('login-password').fill(chosen)
  await person.getByTestId('login-submit').click()
  await expect(person.getByTestId('current-user')).toHaveText('Nowa Osoba')

  await context.close()
})
