package main

// GeoSite category names come from v2fly/domain-list-community. These rules
// precede all user rules, including blocking rules and the proxy fallback.
var protected = []rule{
	{"max", "direct", "domain:max.ru"},
	{"vk", "direct", "geosite:vk"},
	{"ru-banks", "direct", "geosite:category-bank-ru"},
	{"ru-government", "direct", "geosite:category-gov-ru"},
	{"avito", "direct", "geosite:avito"},
	{"ozon", "direct", "geosite:ozon"},
	{"ru-zone", "direct", "domain:ru"},
	{"rf-zone", "direct", "domain:xn--p1ai"},
	{"su-zone", "direct", "domain:su"},
	{"ru-sites", "direct", "geosite:category-ru"},
	{"local", "direct", "geoip:private"},
	{"ru-ip", "direct", "geoip:ru"},
}
