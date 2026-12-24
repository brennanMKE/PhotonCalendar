# Your own app at Google

PhotonCalendar comes without an app at Google, so you make one for yourself. Then nobody else is between you and Google. It takes about ten minutes.

**Nobody has done this for PhotonCalendar yet** (#0010). The steps follow Google's documentation of 2026-12-24, and names in the console may differ.

1. **Sign in** at <https://console.cloud.google.com> with the account whose calendar you want to use, and make a project, for example "PhotonCalendar".
2. **Turn on the Google Calendar API** for the project, under "APIs & Services".
3. **Choose the user type "Personal"** at <https://console.cloud.google.com/auth/overview/personal>. Then only the account that made the app can use it.
   It shows no warning about an unverified app, and the login doesn't end after 7 days. The type
   [can't be changed later](https://support.google.com/cloud/answer/15549945).
4. **Make a client:** "Google Auth platform", "Clients", "Create Client", application type **"Desktop app"**. Write down its client ID and client secret at once,
   because Google may not show the secret again.
5. Put the client ID into the configuration as `appID`, and your address as `account`:

   ```json
   "google": {"account": "you@gmail.com", "appID": "1234567890-example.apps.googleusercontent.com"}
   ```

6. Run `sign-in`. It asks for the client secret, and shows the address of Google's page.

## If you can't choose "Personal"

With the type "External" and the status "Testing", [every login ends after 7 days](https://developers.google.com/identity/protocols/oauth2#expiration). After "Publish app" it doesn't, but
Google may show a page that says the app isn't verified. That is your own app, so you can go on. In a company, "Internal" may be possible. Ask its administrator.

## What the login may do

`sign-in` asks Google only for what the roles in your configuration need, and `photoncalendar check` lists it. Give an agent `edit` only when you want that, and the login
can't change anything before.

## When the login ends

- After `sign-out`, or when you take the app's access away at <https://myaccount.google.com/connections>.
- [After six months without use](https://developers.google.com/identity/protocols/oauth2#expiration).
- When more than 100 logins were made with the same client. Then the oldest ends.

Then agents get no answers, and you run `sign-in` again.
