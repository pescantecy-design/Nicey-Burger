# NICEY BURGER POS — APK

The POS app lives in `www/index.html` and is packed into an Android app with Capacitor.
The Android project is created by GitHub Actions on every build, so you never need Android Studio.

## Build the APK on GitHub

1. Create a repo and upload everything in this folder (keep `.github/`).
2. Open **Actions → Build APK → Run workflow** (or just push to `main`).
3. When it finishes, download **NiceyBurgerPOS-debug** from the run's *Artifacts*.
4. Copy `app-debug.apk` to the phone and install it (allow installs from your file manager if asked).

## Notes

- Receipts print through Android's print dialog (pick your printer there).
- Admin backups save to the phone's **Downloads** folder.
- The APK is a debug build. For Play Store you need a signed release build.
- Change the app name in `capacitor.config.json` and the icon in `resources/icon.png` (1024×1024).

## Step 2: copy your data to the cloud (Phase 7)

This step copies your existing backup file into Supabase. It does not switch the app over yet.
The app still reads and writes this phone's storage until the next step (Phase 6).

1. **Run the new SQL.** In Supabase, open **SQL Editor**, paste `supabase/migrations/006_import_backup.sql`, and click **Run**. It needs 001 to 005 to have run already.
2. **Make a fresh backup first.** In the app, go to **Backup and restore → Download backup**.
3. **Rebuild the APK.** Push this folder to GitHub so the new `supabase-migrate.js` is included, then install the new APK.
4. **Copy.** Sign in as admin, open **Backup and restore → Copy to the cloud**, choose the backup file, and confirm.
5. **Check.** In **Table Editor**, `products`, `categories` and `audit_logs` should now show your data. `audit_logs` also gets a `backup_import` entry.

How the copy stays safe:
- It runs as one database transaction. If any record fails or any check does not match, nothing is written.
- Running it again with the same file is safe. Existing rows are checked, not duplicated.
- Accounts (`users`) are never sent. Their passwords are stored only on the phone.
- Your phone's data is never deleted or changed by the copy.

Not copied yet, so do these before relying on the cloud:
- **Cashier accounts.** They must be re-created in Auth using `005_add_cashier_template.sql`, until the Edge Function is built.
- **Sales made after the copy.** They stay on the phone until the app switches over.

## Phase 6a: catalog module (not wired in yet)

`www/supabase-data.js` handles categories and products. It is not connected to the screens yet. The next step switches the screens over together with stock, sales, and reports, so the numbers stay consistent.

## Restore removed

The Restore button was removed from Backup and restore. Restoring a file would overwrite the shared cloud data for every device. Use Download backup to save a copy, and Copy to the cloud to add a backup file's data to Supabase.

## Offline

The POS and product screens need an internet connection after the switch to Supabase. An offline cache is planned for Phase 9.

## Phase 6: the app now uses Supabase

Products, categories, payment methods, shop settings, stock, sales, voids, transactions, history and the audit log all read from and write to Supabase. The phone no longer keeps business data.

Sales, stock adjustments and voids run as database functions (`commit_sale`, `adjust_stock`, `void_sale`). The database checks the stock and money rules itself.

Not available yet:
- Adding, editing, activating and resetting PINs for cashiers. These need the Edge Function (service role) that is not built yet. Create cashiers with `005_add_cashier_template.sql` for now.
- Demo data. It is disabled in cloud mode.
- Offline use. Phase 9 adds an offline cache.
- Live updates on other devices. Reopen a screen to see new data. Realtime is in Phase 8.

Limits:
- Transactions load the latest 5,000 sales, stock history the latest 2,000 movements, and the audit log the latest 1,000 entries.

## Test checklist (do these in order)

1. Products: add a product. It appears in Supabase `products`, with a `product_costs` row and an `initial` row in `inventory_movements`.
2. Products: edit the price. The change shows in `products`.
3. Inventory: add 5 stock. A row appears in `inventory_movements` with type `add`.
4. POS: sell one item for cash. A row appears in `sales`, its lines in `sale_items`, the stock goes down by 1, and a `sale` movement is recorded.
5. Transactions: void that sale. Its status becomes `voided`, the stock goes back up, and a `void` movement is recorded.
6. Second device: sign in as a cashier. The product list matches. A sale made there shows up in the admin Transactions list after reopening it.
7. Settings: change the shop name. Check the `business_settings` row with key `shop`.
8. Expected message: adding a cashier shows "not available yet".
9. Expected message: with no internet, the screens show "No internet connection" and nothing is saved.

## Phase 8: live updates between devices

`www/supabase-realtime.js` listens for changes to products, categories, payment methods, shop settings and sales. When something changes on any device, the screen that is open on another device reloads on its own. No refresh is needed.

How it behaves:
- Changes that arrive close together are combined into one reload, about 0.4 seconds after the last one.
- If a form or dialog is open, the reload waits until it closes, so nothing is replaced while someone is typing.
- The POS keeps the cart when it reloads, and the stock check runs again.
- Listening starts after sign-in and stops on sign-out.

Limits:
- If two admins edit the same product at the same moment, the last save wins. A version check will be added later.
- Sales and stock changes are checked by the database, so two cashiers cannot sell more than the stock available. The second one gets a message such as "Only 2 of Testing left."
- Live updates only work while the app has internet.

## Test checklist for Phase 8 (two devices)

1. Phone A on the Products screen. Phone B adds a product. It appears on A without reopening the screen.
2. Phone A on the Dashboard. Phone B makes a sale. The totals on A change.
3. Phone B on the POS with items in the cart. Phone A changes a price. B's cart stays and the new price is used.
4. Phone A has a product form open. Phone B changes a product. A's form is not disturbed. When A closes the form, the list updates.
5. Sign out on phone A. Changes made on B should no longer reach A.

## Cashier accounts (Edge Function `manage-cashier`)

Add, edit, activate or deactivate, and reset the PIN of cashiers from the app. The server checks that the person asking is an active admin. The service role key stays on the server.

**Deploy (once, from the Supabase dashboard):**
1. Open **Edge Functions → Deploy a new function → Via Editor**.
2. Name it `manage-cashier`.
3. Paste the whole content of `supabase/functions/manage-cashier/index.ts`, then click **Deploy function**.
4. Keep **Verify JWT** turned on (the default).

**Rules the function enforces:**
- Username: 3 to 20 letters, numbers, dots or underscores, unique.
- Name: 2 to 60 characters.
- PIN: at least 8 characters. Login uses the username and the PIN.
- A new cashier gets the next ID (CSH-002, CSH-003, and so on).
- An admin cannot deactivate their own account, and cannot reset an admin's PIN from this screen.

**Known limit:** after a PIN reset or deactivation, a cashier who is already signed in can keep working until their current session expires (about an hour). Deactivating blocks new sign-ins right away.
