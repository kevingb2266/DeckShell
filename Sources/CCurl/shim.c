#include "CCurl.h"

CURLcode deck_curl_global_init(void)
{
	return curl_global_init(CURL_GLOBAL_DEFAULT);
}

CURLcode deck_curl_perform(CURL *handle)
{
	return curl_easy_perform(handle);
}

const char *deck_curl_strerror(CURLcode code)
{
	return curl_easy_strerror(code);
}

CURLcode deck_curl_setopt_long(CURL *handle, CURLoption option, long value)
{
	return curl_easy_setopt(handle, option, value);
}

CURLcode deck_curl_setopt_offset(CURL *handle, CURLoption option, curl_off_t value)
{
	return curl_easy_setopt(handle, option, value);
}

CURLcode deck_curl_setopt_string(CURL *handle, CURLoption option, const char *value)
{
	return curl_easy_setopt(handle, option, value);
}

CURLcode deck_curl_setopt_pointer(CURL *handle, CURLoption option, void *value)
{
	return curl_easy_setopt(handle, option, value);
}

CURLcode deck_curl_setopt_write(CURL *handle, CURLoption option, curl_write_callback callback)
{
	return curl_easy_setopt(handle, option, callback);
}

CURLcode deck_curl_setopt_read(CURL *handle, CURLoption option, curl_read_callback callback)
{
	return curl_easy_setopt(handle, option, callback);
}

CURLcode deck_curl_setopt_progress(CURL *handle, CURLoption option, curl_xferinfo_callback callback)
{
	return curl_easy_setopt(handle, option, callback);
}
