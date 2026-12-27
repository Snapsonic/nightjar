#!/usr/bin/env node
// Writes supabase/templates/*.html, the account emails Supabase Auth sends
// through Postmark. Edit the wording here, then run:
//
//   node scripts/build-email-templates.mjs
//   npx supabase config push --remote=<supabase-project-ref>
//
// The camera alert email in supabase/functions/notify uses the same look.
import { mkdirSync, writeFileSync } from "node:fs";

const FONT = "-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif";

// Go template fields ({{ .X }}) are filled in by Supabase.
const EMAILS = {
  confirmation: {
    title: "Confirm your email",
    body: "Thanks for signing up for Nightjar. Confirm this is your email address to finish creating your account.",
    button: "Confirm email",
    footer: "If you didn't sign up for Nightjar, you can ignore this email.",
  },
  magic_link: {
    title: "Sign in to Nightjar",
    body: "Use this button to sign in. It works once, so open it in the same browser you requested it from.",
    button: "Sign in",
    footer: "If you didn't ask to sign in, you can ignore this email. Nobody can get in without this link.",
  },
  recovery: {
    title: "Reset your password",
    body: "We got a request to reset the password on your Nightjar account.",
    button: "Reset password",
    footer: "If you didn't ask for this, you can ignore this email. Your password stays the same.",
  },
  invite: {
    title: "You're invited to Nightjar",
    body: "Someone invited you to Nightjar, home security cameras that record to your own disk.",
    button: "Accept invitation",
    footer: "If you weren't expecting this, you can ignore this email.",
  },
  email_change: {
    title: "Confirm your new email",
    body: "Confirm the change of your Nightjar email address from {{ .Email }} to {{ .NewEmail }}.",
    button: "Confirm change",
    footer: "If you didn't ask for this change, don't use the button. Reply to this email and tell us.",
  },
  reauthentication: {
    title: "Your Nightjar code",
    body: "Enter this code to confirm it's you:",
    code: true,
    footer: "If you didn't ask for a code, you can ignore this email.",
  },
};

function render({ title, body, button, code, footer }) {
  const action = code
    ? `<p class="ink" style="margin:20px 0 0;font-size:30px;line-height:1.3;font-weight:700;letter-spacing:4px;color:#14161b;">{{ .Token }}</p>`
    : `<table role="presentation" cellpadding="0" cellspacing="0" border="0" style="margin-top:24px;">
                <tr>
                  <td bgcolor="#f0ab3c" style="border-radius:8px;background-color:#f0ab3c;">
                    <a href="{{ .ConfirmationURL }}" target="_blank" style="display:inline-block;padding:13px 26px;font-family:${FONT};font-size:16px;line-height:1.25;font-weight:600;color:#14161b;text-decoration:none;">${button}</a>
                  </td>
                </tr>
              </table>
              <p class="soft" style="margin:24px 0 0;font-size:13px;line-height:1.5;color:#5d636f;">Button not working? <a class="soft" href="{{ .ConfirmationURL }}" target="_blank" style="color:#5d636f;text-decoration:underline;">Open this link instead</a>.</p>`;
  return `<!DOCTYPE html>
<html lang="en">
  <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="color-scheme" content="light dark">
    <meta name="supported-color-schemes" content="light dark">
    <title>${title}</title>
    <style>
      @media (prefers-color-scheme: dark) {
        .page { background-color: #0b0c0f !important; }
        .card { background-color: #1b1e25 !important; }
        .ink { color: #edebe5 !important; }
        .soft { color: #adb2bc !important; }
      }
    </style>
  </head>
  <body class="page" style="margin:0;padding:0;background-color:#eef0f3;">
    <table class="page" role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="background-color:#eef0f3;">
      <tr>
        <td align="center" style="padding:32px 16px;">
          <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:480px;">
            <tr>
              <td style="padding:0 4px 16px;font-family:${FONT};">
                <img src="https://app.nightjar.ca/icon-192.png" width="32" height="32" alt="" style="display:inline-block;vertical-align:middle;border:0;border-radius:8px;">
                <span class="ink" style="padding-left:8px;font-size:17px;font-weight:600;vertical-align:middle;color:#14161b;">Nightjar</span>
              </td>
            </tr>
            <tr>
              <td class="card" style="padding:32px;border-radius:12px;background-color:#ffffff;font-family:${FONT};">
              <h1 class="ink" style="margin:0;font-size:24px;line-height:1.25;font-weight:700;color:#14161b;">${title}</h1>
              <p class="ink" style="margin:12px 0 0;font-size:16px;line-height:1.5;color:#14161b;">${body}</p>
              ${action}
              </td>
            </tr>
            <tr>
              <td class="soft" style="padding:20px 4px 0;font-family:${FONT};font-size:13px;line-height:1.5;color:#5d636f;">${footer}</td>
            </tr>
          </table>
        </td>
      </tr>
    </table>
  </body>
</html>
`;
}

const dir = new URL("../supabase/templates/", import.meta.url);
mkdirSync(dir, { recursive: true });
for (const [name, email] of Object.entries(EMAILS)) {
  writeFileSync(new URL(`${name}.html`, dir), render(email));
}
console.log(`Wrote ${Object.keys(EMAILS).length} templates to supabase/templates`);
