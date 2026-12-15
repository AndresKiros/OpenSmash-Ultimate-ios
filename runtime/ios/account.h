/* (iOS port) The OpenSmash account: the official lobbies' sign-in ticket (ios/account.m). */
#pragma once
#ifdef __cplusplus
extern "C" {
#endif
void ios_account_start(void);           /* at start: a session kept from before resumed, its ticket renewed */
void ios_account_sign_in(void);         /* the accounts site in a sheet; then the session and the ticket */
void ios_account_sign_out(void);        /* the session and the ticket forgotten */
const char *ios_account_status(void);   /* "signed in as <name>", "not signed in (...)", ... */
#ifdef __cplusplus
}
#endif
