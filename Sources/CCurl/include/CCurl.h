//
//  CCurl.h
//  DeckShell
//
//  Thin, explicitly typed wrappers over libcurl's variadic `curl_easy_setopt`.
//  Swift cannot tell how to pass every kind of argument to a C variadic, so each
//  argument kind gets its own function. libcurl itself is the one shipped with macOS.
//

#ifndef DECKSHELL_CCURL_H
#define DECKSHELL_CCURL_H

#include <curl/curl.h>

#ifdef __cplusplus
extern "C" {
#endif

CURLcode deck_curl_global_init(void);
CURLcode deck_curl_perform(CURL *handle);
const char *deck_curl_strerror(CURLcode code);
CURLcode deck_curl_setopt_long(CURL *handle, CURLoption option, long value);
CURLcode deck_curl_setopt_offset(CURL *handle, CURLoption option, curl_off_t value);
CURLcode deck_curl_setopt_string(CURL *handle, CURLoption option, const char *value);
CURLcode deck_curl_setopt_pointer(CURL *handle, CURLoption option, void *value);
CURLcode deck_curl_setopt_write(CURL *handle, CURLoption option, curl_write_callback callback);
CURLcode deck_curl_setopt_read(CURL *handle, CURLoption option, curl_read_callback callback);
CURLcode deck_curl_setopt_progress(CURL *handle, CURLoption option, curl_xferinfo_callback callback);

#ifdef __cplusplus
}
#endif

#endif /* DECKSHELL_CCURL_H */
