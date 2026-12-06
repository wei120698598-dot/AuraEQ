use serde::Serialize;
use std::process::Command;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct QqSong {
    pub mid: String,
    pub name: String,
    pub singer: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct QqSongPage {
    pub songs: Vec<QqSong>,
    pub total: u64,
    pub has_more: bool,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct QqPlaylist {
    pub id: String,
    pub name: String,
    pub count: u64,
    pub cover: String,
}

/// Extracts numeric `uin` from a Cookie header string (handles `uin=o0123456`, `p_uin=...`, `wxuin=...`).
pub fn extract_uin(cookie: &str) -> String {
    for part in cookie.split(';') {
        let kv = part.trim();
        for prefix in ["uin=", "p_uin=", "wxuin="] {
            if let Some(val) = kv.strip_prefix(prefix) {
                let digits: String = val.chars().filter(|c| c.is_ascii_digit()).collect();
                let trimmed = digits.trim_start_matches('0');
                if !trimmed.is_empty() {
                    return trimmed.to_string();
                }
            }
        }
    }
    "0".to_string()
}

pub fn has_auth_cookie(cookie: &str) -> bool {
    let lower = cookie.to_lowercase();
    lower.contains("qm_keyst=")
        || lower.contains("qqmusic_key=")
        || lower.contains("p_skey=")
        || lower.contains("wxuin=")
}

pub fn search_songs(query: &str, page: u32, cookie: Option<&str>) -> Result<QqSongPage, String> {
    let q = query.trim();
    if q.is_empty() {
        return Ok(QqSongPage {
            songs: vec![],
            total: 0,
            has_more: false,
        });
    }

    // 1. Try full paginated desktop search (30/page) first (works great when logged in)
    let page_num = page.max(1);
    let uin = cookie.map(extract_uin).unwrap_or_else(|| "0".to_string());
    let body = serde_json::json!({
        "comm": { "ct": "19", "cv": "1859", "uin": uin },
        "req": {
            "method": "DoSearchForQQMusicDesktop",
            "module": "music.search.SearchCgiService",
            "param": {
                "grp": 1,
                "num_per_page": 30,
                "page_num": page_num,
                "query": q,
                "search_type": 0
            }
        }
    })
    .to_string();

    let mut cmd = Command::new("curl");
    cmd.args([
        "-s",
        "--max-time",
        "6",
        "https://u.y.qq.com/cgi-bin/musicu.fcg",
        "-H",
        "Referer: https://y.qq.com/",
        "-H",
        "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
        "-d",
        &body,
    ]);
    if let Some(c) = cookie {
        if !c.trim().is_empty() {
            cmd.args(["-H", &format!("Cookie: {}", c.trim())]);
        }
    }
    if let Ok(output) = cmd.output() {
        if let Ok(val) = serde_json::from_slice::<serde_json::Value>(&output.stdout) {
            if let Some(list) = val.pointer("/req/data/body/song/list").and_then(|v| v.as_array()) {
                if !list.is_empty() {
                    let total = val
                        .pointer("/req/data/meta/sum")
                        .and_then(|v| v.as_u64())
                        .unwrap_or(list.len() as u64);
                    let mut songs = Vec::with_capacity(list.len());
                    for item in list {
                        let mid = item.get("mid").and_then(|v| v.as_str()).unwrap_or("").to_string();
                        let name = item.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
                        let singer = item
                            .get("singer")
                            .and_then(|v| v.as_array())
                            .map(|arr| {
                                arr.iter()
                                    .filter_map(|s| s.get("name").and_then(|n| n.as_str()))
                                    .collect::<Vec<_>>()
                                    .join(" / ")
                            })
                            .unwrap_or_default();
                        if !mid.is_empty() && !name.is_empty() {
                            songs.push(QqSong { mid, name, singer });
                        }
                    }
                    let loaded = (page_num as u64) * 30;
                    return Ok(QqSongPage {
                        has_more: loaded < total && !songs.is_empty(),
                        total,
                        songs,
                    });
                }
            }
        }
    }

    // 2. Fallback to fast public smartbox search when unauthenticated
    if page_num > 1 {
        return Ok(QqSongPage {
            songs: vec![],
            total: 0,
            has_more: false,
        });
    }
    let output = Command::new("curl")
        .args([
            "-sG",
            "--max-time",
            "8",
            "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg",
            "--data-urlencode",
            &format!("key={q}"),
            "--data-urlencode",
            "format=json",
            "-H",
            "Referer: https://y.qq.com/",
            "-H",
            "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
        ])
        .output()
        .map_err(|e| format!("curl failed: {e}"))?;

    let val: serde_json::Value =
        serde_json::from_slice(&output.stdout).map_err(|e| format!("parse search failed: {e}"))?;

    let mut out = Vec::new();
    if let Some(list) = val.pointer("/data/song/itemlist").and_then(|v| v.as_array()) {
        for item in list {
            let mid = item.get("mid").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let name = item.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let singer = item.get("singer").and_then(|v| v.as_str()).unwrap_or("").to_string();
            if !mid.is_empty() && !name.is_empty() {
                out.push(QqSong { mid, name, singer });
            }
        }
    }
    let total = out.len() as u64;
    Ok(QqSongPage {
        songs: out,
        total,
        has_more: false,
    })
}

pub fn get_user_playlists(cookie: &str) -> Result<Vec<QqPlaylist>, String> {
    let mut playlists: Vec<QqPlaylist> = Vec::new();

    if has_auth_cookie(cookie) {
        let uin = extract_uin(cookie);
        let url = format!(
            "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&reqfrom=1&userid={uin}&format=json"
        );
        if let Ok(output) = Command::new("curl")
            .args([
                "-s",
                "--max-time",
                "8",
                &url,
                "-H",
                "Referer: https://y.qq.com/",
                "-H",
                "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
                "-H",
                &format!("Cookie: {}", cookie.trim()),
            ])
            .output()
        {
            if let Ok(val) = serde_json::from_slice::<serde_json::Value>(&output.stdout) {
                // 1. "我喜欢" (Liked songs)
                if let Some(mymusic) = val.pointer("/data/mymusic").and_then(|v| v.as_array()) {
                    for m in mymusic {
                        let id = value_to_id(m.get("id"));
                        let title = m.get("title").and_then(|v| v.as_str()).unwrap_or("我喜欢");
                        let num = m.get("num0").and_then(|v| v.as_u64()).unwrap_or(0);
                        let pic = m.get("laypic").and_then(|v| v.as_str()).unwrap_or("");
                        if !id.is_empty() && id != "0" {
                            playlists.push(QqPlaylist {
                                id,
                                name: title.to_string(),
                                count: num,
                                cover: pic.replace("http://", "https://"),
                            });
                        }
                    }
                }
                // 2. User-created playlists
                if let Some(mydiss) = val.pointer("/data/mydiss/list").and_then(|v| v.as_array()) {
                    for d in mydiss {
                        let id = value_to_id(d.get("dissid"));
                        let title = d.get("title").and_then(|v| v.as_str()).unwrap_or("");
                        let cnt = d.get("subtitle").and_then(|v| v.as_str()).unwrap_or("");
                        let num: u64 = cnt
                            .chars()
                            .take_while(|c| c.is_ascii_digit())
                            .collect::<String>()
                            .parse()
                            .unwrap_or(0);
                        let pic = d.get("picurl").and_then(|v| v.as_str()).unwrap_or("");
                        if !id.is_empty() && !title.is_empty() {
                            playlists.push(QqPlaylist {
                                id,
                                name: title.to_string(),
                                count: num,
                                cover: pic.replace("http://", "https://"),
                            });
                        }
                    }
                }
            }
        }
    }

    // Curated public playlists (clean titles, no emoji clutter)
    let featured = [
        ("7382629476", "热歌精选", 0),
        ("8801476444", "深夜氛围", 0),
        ("7217720898", "华语经典", 0),
    ];
    for (id, name, count) in featured {
        if !playlists.iter().any(|p| p.id == id) {
            playlists.push(QqPlaylist {
                id: id.to_string(),
                name: name.to_string(),
                count,
                cover: String::new(),
            });
        }
    }

    Ok(playlists)
}

pub fn get_playlist_songs(
    disstid: &str,
    offset: u32,
    limit: u32,
    cookie: Option<&str>,
) -> Result<QqSongPage, String> {
    let page_size = limit.clamp(20, 100);
    let url = format!(
        "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0&disstid={disstid}&song_begin={offset}&song_num={page_size}&format=json"
    );
    let mut cmd = Command::new("curl");
    cmd.args([
        "-s",
        "--max-time",
        "10",
        &url,
        "-H",
        "Referer: https://y.qq.com/",
        "-H",
        "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
    ]);
    if let Some(c) = cookie {
        if !c.trim().is_empty() {
            cmd.args(["-H", &format!("Cookie: {}", c.trim())]);
        }
    }
    let output = cmd.output().map_err(|e| format!("curl playlist failed: {e}"))?;
    let val: serde_json::Value =
        serde_json::from_slice(&output.stdout).map_err(|e| format!("parse playlist failed: {e}"))?;

    let total = val
        .pointer("/cdlist/0/total_song_num")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);

    let mut out = Vec::new();
    if let Some(list) = val.pointer("/cdlist/0/songlist").and_then(|v| v.as_array()) {
        for item in list {
            let mid = item
                .get("songmid")
                .or_else(|| item.get("mid"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let name = item
                .get("songname")
                .or_else(|| item.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let singer = item
                .get("singer")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|s| s.get("name").and_then(|n| n.as_str()))
                        .collect::<Vec<_>>()
                        .join(" / ")
                })
                .unwrap_or_default();
            if !mid.is_empty() && !name.is_empty() {
                out.push(QqSong { mid, name, singer });
            }
        }
    }
    let loaded = (offset as u64) + (out.len() as u64);
    let has_more = total > loaded && !out.is_empty();
    Ok(QqSongPage {
        songs: out,
        total: total.max(loaded),
        has_more,
    })
}

pub fn get_lyric(songmid: &str) -> Result<String, String> {
    let url = format!(
        "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid={songmid}&format=json&nobase64=1"
    );
    let output = Command::new("curl")
        .args([
            "-s",
            "--max-time",
            "8",
            &url,
            "-H",
            "Referer: https://y.qq.com/",
            "-H",
            "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
        ])
        .output()
        .map_err(|e| format!("curl lyric failed: {e}"))?;

    let val: serde_json::Value =
        serde_json::from_slice(&output.stdout).map_err(|e| format!("parse lyric failed: {e}"))?;

    let raw = val
        .get("lyric")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    Ok(decode_html_entities(&raw))
}

pub fn get_play_url(songmid: &str, cookie: Option<&str>) -> Result<String, String> {
    let uin = cookie.map(extract_uin).unwrap_or_else(|| "0".to_string());
    let body = serde_json::json!({
        "req_0": {
            "module": "vkey.GetVkeyServer",
            "method": "CgiGetVkey",
            "param": {
                "guid": "10000",
                "songmid": [songmid],
                "songtype": [0],
                "uin": uin,
                "loginflag": 1,
                "platform": "20"
            }
        }
    })
    .to_string();

    let mut cmd = Command::new("curl");
    cmd.args([
        "-s",
        "--max-time",
        "8",
        "https://u.y.qq.com/cgi-bin/musicu.fcg",
        "-H",
        "Referer: https://y.qq.com/",
        "-H",
        "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
        "-d",
        &body,
    ]);
    if let Some(c) = cookie {
        let trimmed = c.trim();
        if !trimmed.is_empty() {
            cmd.args(["-H", &format!("Cookie: {trimmed}")]);
        }
    }

    let output = cmd.output().map_err(|e| format!("curl vkey failed: {e}"))?;
    let val: serde_json::Value =
        serde_json::from_slice(&output.stdout).map_err(|e| format!("parse vkey failed: {e}"))?;

    let purl = val
        .pointer("/req_0/data/midurlinfo/0/purl")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    if purl.is_empty() {
        return Err("需要登录 QQ 音乐 VIP 才能播放完整音源（歌词已同步）".to_string());
    }

    let sip = val
        .pointer("/req_0/data/sip/0")
        .and_then(|v| v.as_str())
        .unwrap_or("https://ws.stream.qqmusic.qq.com/");
    let base = sip.replace("http://", "https://");
    Ok(format!("{base}{purl}"))
}

fn value_to_id(v: Option<&serde_json::Value>) -> String {
    match v {
        Some(serde_json::Value::String(s)) => s.clone(),
        Some(serde_json::Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

fn decode_html_entities(s: &str) -> String {
    s.replace("&apos;", "'")
        .replace("&#39;", "'")
        .replace("&quot;", "\"")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
}
