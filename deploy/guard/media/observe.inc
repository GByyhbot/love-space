# Include once at http scope next to the active access_log declarations.
# Only fixed route labels reach the log. Do not log raw URI or query strings.
map $request_uri $media_observation {
    default "";
    ~^/api/watch/image(?:\?|$) watch_image;
    ~^/api/drama-part(?:/|\?|$) drama_part;
    ~^/api/(?:status|routes)(?:\?|$) "";
    ~^/api/ api_other;
    ~^/media/ media_other;
    ~^/apk/ apk;
}
log_format media_observation_json escape=json
    '{"at":$msec,"id":"$request_id","route":"$media_observation","method":"$request_method",'
    '"status":$status,"seconds":$request_time,"upstream":"$upstream_addr",'
    '"upstream_status":"$upstream_status","header_seconds":"$upstream_header_time","upstream_seconds":"$upstream_response_time"}';
access_log /audit/business.jsonl media_observation_json if=$media_observation;
