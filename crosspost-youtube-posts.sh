#!/usr/bin/env bash
set -euo pipefail

TEST_MODE=0
INIT_MODE=0
if [[ "${1:-}" == "--test" ]]; then
  TEST_MODE=1
elif [[ "${1:-}" == "--init" ]]; then
  INIT_MODE=1
elif [[ "${1:-}" != "" ]]; then
  echo "Usage: $0 [--test|--init]"
  exit 1
fi

# ---------------------------------------------------------------------------
# CONFIG (loaded from .env next to this script — see .env.example)
# ---------------------------------------------------------------------------
SCRIPT_SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$SCRIPT_SOURCE_DIR/.env}"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

CHANNEL_ID="${YOUTUBE_CHANNEL_ID:-}"
SEEN_FILE="$SCRIPT_SOURCE_DIR/seen-youtube-post-ids.txt"

GHOST_URL="${GHOST_URL:-}"
GHOST_ADMIN_KEY="${GHOST_ADMIN_KEY:-}"
GHOST_NEWSLETTER_SLUG="${GHOST_NEWSLETTER_SLUG:-default-newsletter}"
GHOST_TAG="${YOUTUBE_GHOST_TAG:-YT Community Posts}"
GHOST_VISIBILITY="${YOUTUBE_GHOST_VISIBILITY:-public}"

# Newsletter audience. Defaults to match the post's visibility so the email
# reaches the same people who can see the post (paid -> paid members only,
# otherwise -> all members). Override independently with
# YOUTUBE_GHOST_EMAIL_SEGMENT (all / status:free / status:-free).
case "$GHOST_VISIBILITY" in
  paid) DEFAULT_EMAIL_SEGMENT="status:-free" ;;
  *)    DEFAULT_EMAIL_SEGMENT="all" ;;
esac
GHOST_EMAIL_SEGMENT="${YOUTUBE_GHOST_EMAIL_SEGMENT:-$DEFAULT_EMAIL_SEGMENT}"

# Icon shown in the bookmark card linking back to YouTube. Leave unset to have
# the script upload YT_Icon.png (next to this script) to Ghost once and reuse
# that URL (cached in ICON_CACHE_FILE).
BOOKMARK_ICON="${YOUTUBE_BOOKMARK_ICON:-}"
ICON_SOURCE_FILE="$SCRIPT_SOURCE_DIR/YT_Icon.png"
ICON_CACHE_FILE="$SCRIPT_SOURCE_DIR/youtube-bookmark-icon-url.txt"
# Thumbnail for the bookmark card when the post has no image. Leave unset to
# show no thumbnail.
BOOKMARK_THUMBNAIL="${YOUTUBE_BOOKMARK_THUMBNAIL:-}"

for var in CHANNEL_ID GHOST_URL GHOST_ADMIN_KEY; do
  if [[ -z "${!var}" ]]; then
    echo "ERROR: $var is not set. Copy .env.example to .env (next to this script) and fill it in." >&2
    exit 1
  fi
done

# Bare host of the Ghost instance (e.g. "joelplus.com"), used to detect
# community posts that link back to the site and to tag outbound YouTube URLs.
GHOST_DOMAIN="${GHOST_URL#*://}"
GHOST_DOMAIN="${GHOST_DOMAIN%%/*}"

touch "$SEEN_FILE"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

url_is_reachable() {
  curl -sfL -o /dev/null --max-time 20 "$1"
}

# Upload a local image file to Ghost. Prints the Ghost-hosted URL.
# $1 = file, $2 = content type, $3 = filename (without extension)
upload_image_to_ghost() {
  local file="$1" ctype="$2" name="$3" ext response status body
  case "$ctype" in
    image/png)  ext="png" ;;
    image/gif)  ext="gif" ;;
    image/webp) ext="webp" ;;
    *)          ext="jpg" ;;
  esac

  response="$(curl -s -w '\nHTTP_STATUS:%{http_code}\n' \
    -X POST "$GHOST_URL/ghost/api/admin/images/upload/" \
    -H "Authorization: Ghost $TOKEN" \
    -F "file=@${file};filename=${name}.${ext};type=${ctype}" \
    -F "purpose=image")"

  status="$(printf '%s' "$response" | sed -n 's/^HTTP_STATUS://p')"
  body="$(printf '%s' "$response" | sed '/^HTTP_STATUS:/d')"

  if [[ "$status" != "201" ]]; then
    echo "WARNING: Ghost image upload failed with HTTP $status: $body" >&2
    return 1
  fi

  printf '%s' "$body" | json_get "['images'][0]['url']"
}

# Download a YouTube image (trying each space-separated candidate URL in
# order, full resolution first) and re-host it on Ghost. Prints the Ghost URL,
# or the best YouTube URL if the download/upload didn't work, or nothing.
# $1 = candidate URLs, $2 = filename (without extension)
rehost_image() {
  local candidates="$1" name="$2" file url ctype
  file="$WORK_DIR/image"

  for url in $candidates; do
    ctype="$(curl -sL --fail --max-time 60 -o "$file" -w '%{content_type}' "$url" 2>/dev/null)" || continue
    ctype="${ctype%%;*}"
    [[ "$ctype" == image/* ]] || continue

    if upload_image_to_ghost "$file" "$ctype" "$name"; then
      return 0
    fi
    echo "WARNING: hot-linking YouTube image instead: $url" >&2
    printf '%s\n' "$url"
    return 0
  done

  echo "WARNING: could not download any version of image $name" >&2
  printf '%s\n' "${candidates%% *}"
}

# Work out which icon URL to use in the bookmark card. Prints it, or nothing
# if no working icon could be found (the card is then rendered without one).
resolve_bookmark_icon() {
  local cached url

  if [[ -n "$BOOKMARK_ICON" ]]; then
    if url_is_reachable "$BOOKMARK_ICON"; then
      printf '%s\n' "$BOOKMARK_ICON"
      return
    fi
    echo "WARNING: YOUTUBE_BOOKMARK_ICON ($BOOKMARK_ICON) doesn't load; falling back to uploading $(basename "$ICON_SOURCE_FILE")." >&2
  fi

  if [[ -s "$ICON_CACHE_FILE" ]]; then
    cached="$(head -n 1 "$ICON_CACHE_FILE")"
    if url_is_reachable "$cached"; then
      printf '%s\n' "$cached"
      return
    fi
  fi

  if [[ -f "$ICON_SOURCE_FILE" ]] && url="$(upload_image_to_ghost "$ICON_SOURCE_FILE" "image/png" "youtube-icon")"; then
    printf '%s\n' "$url" > "$ICON_CACHE_FILE"
    printf '%s\n' "$url"
    return
  fi

  echo "WARNING: no bookmark icon available; the YouTube link card will have no icon." >&2
}


base64url() {
  openssl base64 -A | tr '+/' '-_' | tr -d '='
}

json_escape() {
  python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))'
}

html_escape() {
  python3 -c 'import html,sys; print(html.escape(sys.stdin.read().strip(), quote=True))'
}

json_get() {
  python3 -c "import json,sys; print(json.load(sys.stdin)$1)"
}

truncate_300() {
  python3 -c 'import sys; print(sys.stdin.read().strip()[:300])'
}

make_ghost_token() {
  local key_id key_secret now exp header payload unsigned signature

  IFS=':' read -r key_id key_secret <<< "$GHOST_ADMIN_KEY"

  now="$(date +%s)"
  exp="$((now + 300))"

  header="$(printf '{"alg":"HS256","typ":"JWT","kid":"%s"}' "$key_id" | base64url)"
  payload="$(printf '{"iat":%s,"exp":%s,"aud":"/admin/"}' "$now" "$exp" | base64url)"
  unsigned="${header}.${payload}"

  signature="$(printf '%s' "$unsigned" \
    | openssl dgst -binary -sha256 -mac HMAC -macopt "hexkey:$key_secret" \
    | base64url)"

  printf '%s.%s\n' "$unsigned" "$signature"
}

if [[ "$TEST_MODE" -eq 1 ]]; then
  echo "TEST MODE: posts will be created as drafts only. No publishing, no emails."
fi

HTML_TMP="$WORK_DIR/page.html"
curl -L -s "https://www.youtube.com/channel/${CHANNEL_ID}/posts" > "$HTML_TMP"

mapfile -t POST_ROWS < <(
  python3 - "$HTML_TMP" "$GHOST_DOMAIN" <<'PY'
import html as html_lib
import json
import re
import sys
from urllib.parse import parse_qs, urlparse

with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as f:
    page = f.read()

ghost_domain = sys.argv[2].lower()

# The posts tab embeds all post data as a JSON object assigned to ytInitialData.
m = re.search(r'(?:var\s+ytInitialData|window\["ytInitialData"\])\s*=\s*', page)
if not m:
    sys.exit(0)
try:
    data, _ = json.JSONDecoder().raw_decode(page, m.end())
except ValueError:
    sys.exit(0)

POST_KEYS = ("backstagePostRenderer", "sharedPostRenderer")


def find_posts(node, parent_key=None):
    """Yield (renderer_key, post_dict) in page order (newest first)."""
    if isinstance(node, dict):
        if parent_key in POST_KEYS or ("postId" in node and parent_key not in POST_KEYS):
            if "postId" in node:
                yield parent_key, node
                return  # don't descend: a shared post nests someone else's post
        for k, v in node.items():
            yield from find_posts(v, k)
    elif isinstance(node, list):
        for v in node:
            yield from find_posts(v, parent_key)


FIFE_HOSTS = ("ggpht.com", "googleusercontent.com")


def image_candidates(image):
    """Return download candidates for a thumbnails object, best first.

    YouTube serves post images from its image CDN with size/crop parameters
    after the first '=' (e.g. '=s1080-c-fcrop64=...' gives a square crop).
    Replacing them with '=s0' returns the original, uncropped upload.
    """
    thumbs = (image or {}).get("thumbnails") or []
    if not thumbs:
        return []
    best = max(thumbs, key=lambda t: (t.get("width") or 0) * (t.get("height") or 0))
    url = best.get("url") or ""
    if url.startswith("//"):
        url = "https:" + url
    if not url:
        return []
    cands = []
    host = urlparse(url).netloc
    if any(host.endswith(h) for h in FIFE_HOSTS) and "=" in url:
        base = url.split("=", 1)[0]
        cands += [base + "=s0", base + "=s4096"]
    cands.append(url)
    return cands


def link_for(endpoint):
    if not endpoint:
        return None
    url = (endpoint.get("urlEndpoint") or {}).get("url") or (
        ((endpoint.get("commandMetadata") or {}).get("webCommandMetadata") or {}).get("url")
    )
    if not url:
        return None
    if url.startswith("/"):
        url = "https://www.youtube.com" + url
    p = urlparse(url)
    if p.netloc.endswith("youtube.com") and p.path == "/redirect":
        q = parse_qs(p.query).get("q")
        if q:
            url = q[0]
    return url


def text_runs(content):
    if not content:
        return []
    if "runs" in content:
        return content["runs"]
    if "simpleText" in content:
        return [{"text": content["simpleText"]}]
    return []


def runs_to_html(runs):
    """Turn YouTube text runs into Ghost-friendly <p> paragraphs."""
    lines = [[]]  # each line: list of (raw_text, html_fragment)
    for run in runs:
        href = link_for(run.get("navigationEndpoint"))
        for i, part in enumerate((run.get("text") or "").split("\n")):
            if i > 0:
                lines.append([])
            if not part:
                continue
            if href and part.endswith("...") and not href.startswith("https://www.youtube.com/"):
                part = href
            frag = html_lib.escape(part)
            if run.get("bold"):
                frag = f"<strong>{frag}</strong>"
            if run.get("italics"):
                frag = f"<em>{frag}</em>"
            if href:
                frag = f'<a href="{html_lib.escape(href, quote=True)}">{frag}</a>'
            lines[-1].append((part, frag))

    paragraphs, current = [], []
    for line in lines:
        if "".join(raw for raw, _ in line).strip():
            current.append("".join(frag for _, frag in line))
        elif current:
            paragraphs.append(current)
            current = []
    if current:
        paragraphs.append(current)
    return "".join("<p>" + "<br>".join(p) + "</p>" for p in paragraphs)


seen = set()
for renderer, post in find_posts(data):
    post_id = post.get("postId")
    if not post_id or post_id in seen:
        continue
    seen.add(post_id)

    runs = text_runs(post.get("contentText") or post.get("content"))
    text = "".join(r.get("text", "") for r in runs)
    first_line = text.strip().splitlines()[0] if text.strip() else "YouTube Community Post"

    attachment = post.get("backstageAttachment") or {}
    images = []
    poll_html = ""
    video_id = ""
    video_title = ""

    if renderer == "sharedPostRenderer":
        post_type, recreatable = "shared", False
    elif "quizRenderer" in attachment or "pollRenderer" in attachment:
        # Recreate polls and quizzes as a read-only list of their choices
        # (choices with images get an image card each, captioned with the
        # choice text). Quiz answers are deliberately left out. Images are
        # referenced by __YT_IMAGE_n__ placeholders that the bash side swaps
        # for the re-hosted URLs.
        is_quiz = "quizRenderer" in attachment
        renderer_data = attachment["quizRenderer" if is_quiz else "pollRenderer"]
        items, figures = [], []
        for c in renderer_data.get("choices") or []:
            # Unwrap {"somethingRenderer": {...}} wrappers if present.
            if isinstance(c, dict) and len(c) == 1:
                (only_key, only_val), = c.items()
                if only_key.endswith("Renderer") and isinstance(only_val, dict):
                    c = only_val
            label = html_lib.escape("".join(r.get("text", "") for r in text_runs(c.get("text"))).strip())
            cands = image_candidates(c.get("image"))
            if cands:
                images.append(cands)
                caption = f"<figcaption>{label}</figcaption>" if label else ""
                figures.append(
                    f'<figure class="kg-card kg-image-card kg-card-hascaption">'
                    f'<img src="__YT_IMAGE_{len(images)}__" class="kg-image" alt="{label}" loading="lazy">'
                    f'{caption}</figure>'
                )
            elif label:
                items.append(f"<li>{label}</li>")
        poll_html = "".join(figures)
        if items:
            poll_html += "<ul>" + "".join(items) + "</ul>"
        if poll_html:
            poll_html = f"<h2>{'QUIZ' if is_quiz else 'POLL'} OPTIONS</h2>" + poll_html
        if is_quiz:
            post_type = "quiz"
        else:
            post_type = "image_poll" if images else "poll"
        recreatable = bool(poll_html)
    elif "backstageImageRenderer" in attachment:
        cands = image_candidates(attachment["backstageImageRenderer"].get("image"))
        if cands:
            images.append(cands)
        post_type, recreatable = "post", True
    elif "postMultiImageRenderer" in attachment:
        for item in attachment["postMultiImageRenderer"].get("images") or []:
            cands = image_candidates((item.get("backstageImageRenderer") or {}).get("image"))
            if cands:
                images.append(cands)
        post_type, recreatable = "post", True
    elif "videoRenderer" in attachment:
        vr = attachment["videoRenderer"]
        video_id = vr.get("videoId") or ""
        video_title = "".join(r.get("text", "") for r in text_runs(vr.get("title")))
        post_type, recreatable = "post", bool(video_id)
    elif not attachment:
        post_type, recreatable = "post", bool(text.strip())
    else:
        # Unknown attachment type: don't try to recreate, just link to it.
        post_type, recreatable = "post", False

    body_html = ""
    if recreatable:
        text_html = runs_to_html(runs)
        if text_html:
            body_html = "<h2>POST BODY</h2>" + text_html
        body_html += poll_html

    has_ghost_domain_link = bool(ghost_domain) and ghost_domain in json.dumps(post).lower()

    print(json.dumps({
        "post_id": post_id,
        "first_line": first_line,
        "post_type": post_type,
        "recreatable": recreatable,
        "body_html": body_html,
        # One line per image (in post order), each a space-separated list of
        # download candidates, best first.
        "images": "\n".join(" ".join(c) for c in images),
        "video_id": video_id,
        "video_title": video_title,
        "has_ghost_domain_link": has_ghost_domain_link,
    }, ensure_ascii=False))
PY
)

if [[ "${#POST_ROWS[@]}" -eq 0 ]]; then
  echo "No YouTube Community posts found."
  exit 1
fi

NEW_COUNT=0
ICON_RESOLVED=0
ICON_URL=""

for (( i=${#POST_ROWS[@]}-1; i>=0; i-- )); do
  ROW="${POST_ROWS[$i]}"

  POST_ID="$(printf '%s' "$ROW" | json_get "['post_id']")"

  if grep -Fxq "$POST_ID" "$SEEN_FILE"; then
    continue
  fi

  if [[ "$INIT_MODE" -eq 1 ]]; then
    echo "INIT: marking $POST_ID as seen (no Ghost post created)"
    echo "$POST_ID" >> "$SEEN_FILE"
    continue
  fi

  RAW_FIRST_LINE="$(printf '%s' "$ROW" | json_get "['first_line']")"
  POST_TYPE="$(printf '%s' "$ROW" | json_get "['post_type']")"
  RECREATABLE="$(printf '%s' "$ROW" | json_get "['recreatable']")"
  BODY_TEXT_HTML="$(printf '%s' "$ROW" | json_get "['body_html']")"
  VIDEO_ID="$(printf '%s' "$ROW" | json_get "['video_id']")"
  VIDEO_TITLE="$(printf '%s' "$ROW" | json_get "['video_title']")"
  HAS_GHOST_DOMAIN_LINK="$(printf '%s' "$ROW" | json_get "['has_ghost_domain_link']")"
  IMAGE_CANDIDATES=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && IMAGE_CANDIDATES+=("$line")
  done < <(printf '%s' "$ROW" | json_get "['images']")

  RAW_FIRST_LINE="${RAW_FIRST_LINE:-View this YouTube Community post.}"
  POST_TYPE="${POST_TYPE:-post}"

  case "$POST_TYPE" in
    poll)
      TITLE="New YouTube Community Poll"
      TYPE_LABEL="Poll from Joel Kalich"
      ;;
    image_poll)
      TITLE="New YouTube Community Image Poll"
      TYPE_LABEL="Image poll from Joel Kalich"
      ;;
    quiz)
      TITLE="New YouTube Community Quiz"
      TYPE_LABEL="Quiz from Joel Kalich"
      ;;
    *)
      TITLE="New YouTube Community Post"
      TYPE_LABEL="Post from Joel Kalich"
      ;;
  esac

  if [[ "$HAS_GHOST_DOMAIN_LINK" == "True" ]]; then
    echo "Ignoring post because it links to $GHOST_DOMAIN: https://www.youtube.com/post/$POST_ID"
    echo "$POST_ID" >> "$SEEN_FILE"
    continue
  fi

  # Fresh token per post: image downloads/uploads can outlast a 5-minute token.
  TOKEN="$(make_ghost_token)"

  if [[ "$ICON_RESOLVED" -eq 0 ]]; then
    ICON_URL="$(resolve_bookmark_icon)"
    ICON_RESOLVED=1
  fi

  POST_URL="https://www.youtube.com/post/${POST_ID}?ref=${GHOST_DOMAIN}"
  echo "Detected $POST_TYPE (recreatable: $RECREATABLE, images: ${#IMAGE_CANDIDATES[@]}): $POST_URL"

  # Re-host the post's images on Ghost at full resolution, in post order.
  GHOST_IMAGES=()
  for idx in "${!IMAGE_CANDIDATES[@]}"; do
    img_url="$(rehost_image "${IMAGE_CANDIDATES[$idx]}" "yt-post-${POST_ID}-$((idx + 1))")"
    [[ -n "$img_url" ]] && GHOST_IMAGES+=("$img_url")
  done

  FEATURE_IMAGE=""
  if [[ "${#GHOST_IMAGES[@]}" -gt 0 ]]; then
    FEATURE_IMAGE="${GHOST_IMAGES[0]}"
    echo "Cover image: $FEATURE_IMAGE"
  fi

  EXCERPT="$(printf '%s' "$RAW_FIRST_LINE" | truncate_300)"
  EXCERPT_HTML="$(printf '%s' "$EXCERPT" | html_escape)"
  POST_URL_HTML="$(printf '%s' "$POST_URL" | html_escape)"
  TYPE_LABEL_HTML="$(printf '%s' "$TYPE_LABEL" | html_escape)"

  ICON_HTML=""
  if [[ -n "$ICON_URL" ]]; then
    ICON_HTML="<img class=\"kg-bookmark-icon\" src=\"$(printf '%s' "$ICON_URL" | html_escape)\" alt=\"\">"
  fi

  THUMBNAIL_FOR_CARD="${FEATURE_IMAGE:-$BOOKMARK_THUMBNAIL}"
  THUMBNAIL_HTML=""
  if [[ -n "$THUMBNAIL_FOR_CARD" ]]; then
    THUMBNAIL_HTML="
    <div class=\"kg-bookmark-thumbnail\">
      <img src=\"$(printf '%s' "$THUMBNAIL_FOR_CARD" | html_escape)\" alt=\"\" onerror=\"this.style.display = 'none'\">
    </div>"
  fi

  BOOKMARK_HTML="
<figure class=\"kg-card kg-bookmark-card\">
  <a class=\"kg-bookmark-container\" href=\"${POST_URL_HTML}\">
    <div class=\"kg-bookmark-content\">
      <div class=\"kg-bookmark-title\">${TYPE_LABEL_HTML}</div>
      <div class=\"kg-bookmark-description\">${EXCERPT_HTML}</div>
      <div class=\"kg-bookmark-metadata\">
        ${ICON_HTML}
        <span class=\"kg-bookmark-author\">YouTube</span>
        <span class=\"kg-bookmark-publisher\">Joel Kalich</span>
      </div>
    </div>${THUMBNAIL_HTML}
  </a>
</figure>"

  if [[ "$RECREATABLE" == "True" ]]; then
    # Recreate the post in Ghost: text, attached video, all images (the first
    # is also used as the cover) or the poll/quiz choices, each section under
    # its own header. A plain link back to the original goes at the top.
    HTML_BODY="$BODY_TEXT_HTML"

    if [[ -n "$VIDEO_ID" ]]; then
      VIDEO_TITLE_HTML="$(printf '%s' "${VIDEO_TITLE:-YouTube video}" | html_escape)"
      HTML_BODY+="
<h2>POST VIDEO</h2>
<figure class=\"kg-card kg-embed-card\"><iframe width=\"200\" height=\"113\" src=\"https://www.youtube.com/embed/${VIDEO_ID}?feature=oembed\" frameborder=\"0\" allow=\"accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture; web-share\" referrerpolicy=\"strict-origin-when-cross-origin\" allowfullscreen title=\"${VIDEO_TITLE_HTML}\"></iframe></figure>"
    fi

    case "$POST_TYPE" in
      poll|image_poll|quiz)
        # Choice images are already placed in the body; fill them in.
        HTML_BODY="$(python3 -c '
import html, sys
body = sys.argv[1]
for n, url in enumerate(sys.argv[2:], 1):
    body = body.replace(f"__YT_IMAGE_{n}__", html.escape(url, quote=True))
print(body)' "$HTML_BODY" "${GHOST_IMAGES[@]}")"
        if [[ "$POST_TYPE" == "quiz" ]]; then
          LINK_TEXT="TAKE THE QUIZ"
        else
          LINK_TEXT="VOTE IN THE POLL"
        fi
        ;;
      *)
        if [[ "${#GHOST_IMAGES[@]}" -eq 1 ]]; then
          HTML_BODY+="
<h2>POST IMAGE</h2>"
        elif [[ "${#GHOST_IMAGES[@]}" -gt 1 ]]; then
          HTML_BODY+="
<h2>POST IMAGES</h2>"
        fi
        for img_url in "${GHOST_IMAGES[@]}"; do
          HTML_BODY+="
<figure class=\"kg-card kg-image-card\"><img src=\"$(printf '%s' "$img_url" | html_escape)\" class=\"kg-image\" alt=\"\" loading=\"lazy\"></figure>"
        done
        LINK_TEXT="LINK TO POST ON YOUTUBE"
        ;;
    esac

    HTML_BODY="<p><a href=\"${POST_URL_HTML}\">${LINK_TEXT}</a></p>
<hr>
${HTML_BODY}"
  else
    HTML_BODY="$BOOKMARK_HTML"
  fi

  TITLE_JSON="$(printf '%s' "$TITLE" | json_escape)"
  HTML_JSON="$(printf '%s' "$HTML_BODY" | json_escape)"
  EXCERPT_JSON="$(printf '%s' "$EXCERPT" | json_escape)"
  TAG_JSON="$(printf '%s' "$GHOST_TAG" | json_escape)"
  VISIBILITY_JSON="$(printf '%s' "$GHOST_VISIBILITY" | json_escape)"

  if [[ -n "$FEATURE_IMAGE" ]]; then
    FEATURE_IMAGE_JSON="$(printf '%s' "$FEATURE_IMAGE" | json_escape)"
  else
    FEATURE_IMAGE_JSON="null"
  fi

  echo "Creating draft Ghost post for: $POST_URL"
  echo "Title: $TITLE"

  CREATE_RESPONSE="$(curl -s -w '\nHTTP_STATUS:%{http_code}\n' \
    -X POST "$GHOST_URL/ghost/api/admin/posts/?source=html" \
    -H "Authorization: Ghost $TOKEN" \
    -H "Content-Type: application/json" \
    -d "{
      \"posts\": [{
        \"title\": $TITLE_JSON,
        \"html\": $HTML_JSON,
        \"custom_excerpt\": $EXCERPT_JSON,
        \"feature_image\": $FEATURE_IMAGE_JSON,
        \"tags\": [$TAG_JSON],
        \"status\": \"draft\",
        \"visibility\": $VISIBILITY_JSON
      }]
    }")"

  CREATE_STATUS="$(printf '%s' "$CREATE_RESPONSE" | sed -n 's/^HTTP_STATUS://p')"
  CREATE_BODY="$(printf '%s' "$CREATE_RESPONSE" | sed '/^HTTP_STATUS:/d')"

  if [[ "$CREATE_STATUS" != "201" ]]; then
    echo "Ghost draft creation failed with HTTP $CREATE_STATUS"
    echo "$CREATE_BODY"
    exit 1
  fi

  if [[ "$TEST_MODE" -eq 1 ]]; then
    echo "TEST MODE: draft created only. Not publishing or emailing."
    echo "TEST MODE: not adding $POST_ID to $SEEN_FILE"
    NEW_COUNT=$((NEW_COUNT + 1))
    continue
  fi

  POST_GHOST_ID="$(printf '%s' "$CREATE_BODY" | json_get "['posts'][0]['id']")"
  UPDATED_AT="$(printf '%s' "$CREATE_BODY" | json_get "['posts'][0]['updated_at']")"
  UPDATED_AT_JSON="$(printf '%s' "$UPDATED_AT" | json_escape)"

  echo "Publishing and emailing Ghost post: $POST_URL"

  PUBLISH_RESPONSE="$(curl -s -w '\nHTTP_STATUS:%{http_code}\n' \
    -X PUT "$GHOST_URL/ghost/api/admin/posts/${POST_GHOST_ID}/?newsletter=${GHOST_NEWSLETTER_SLUG}&email_segment=${GHOST_EMAIL_SEGMENT}" \
    -H "Authorization: Ghost $TOKEN" \
    -H "Content-Type: application/json" \
    -d "{
      \"posts\": [{
        \"updated_at\": $UPDATED_AT_JSON,
        \"status\": \"published\"
      }]
    }")"

  PUBLISH_STATUS="$(printf '%s' "$PUBLISH_RESPONSE" | sed -n 's/^HTTP_STATUS://p')"
  PUBLISH_BODY="$(printf '%s' "$PUBLISH_RESPONSE" | sed '/^HTTP_STATUS:/d')"

  if [[ "$PUBLISH_STATUS" != "200" ]]; then
    echo "Ghost publish/email failed with HTTP $PUBLISH_STATUS"
    echo "$PUBLISH_BODY"
    exit 1
  fi

  echo "$POST_ID" >> "$SEEN_FILE"
  NEW_COUNT=$((NEW_COUNT + 1))
done

if [[ "$NEW_COUNT" -eq 0 ]]; then
  if [[ "$INIT_MODE" -eq 1 ]]; then
    echo "INIT: no new post IDs found to mark."
  else
    echo "No new YouTube Community posts."
  fi
elif [[ "$TEST_MODE" -eq 1 ]]; then
  echo "TEST MODE: created $NEW_COUNT draft Ghost post(s). No emails sent."
elif [[ "$INIT_MODE" -eq 1 ]]; then
  echo "INIT: marked $NEW_COUNT YouTube post ID(s) as seen. No Ghost posts created."
else
  echo "Created and emailed $NEW_COUNT Ghost post(s)."
fi
