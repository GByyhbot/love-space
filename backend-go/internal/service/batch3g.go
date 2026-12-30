package service

import (
	"context"
	"crypto/rand"
	"crypto/sha1"
	"crypto/subtle"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const sessionTTLSec = 30 * 86400.0

func newSessionToken() (string, error) {
	var b [32]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(b[:]), nil
}

// SetupAccount implements POST /api/setup.
func (s *Service) SetupAccount(ctx context.Context, username, password, name, token, clientIP, peerIP string, proxied bool, nowSec float64) (string, error) {
	if err := s.rateLimitOrError(ctx, "setup", clientIP, 20, 900, nowSec); err != nil {
		return "", err
	}
	required := s.cfg.SetupToken
	if required != "" && subtle.ConstantTimeCompare([]byte(required), []byte(token)) != 1 {
		return "", errForbidden("初始化口令不正确")
	}
	if required == "" && (proxied || (peerIP != "127.0.0.1" && peerIP != "::1")) {
		return "", errForbidden("请在服务器设置 SETUP_TOKEN 后初始化")
	}
	hashed, err := crypto.PasswordHash(password, 10)
	if err != nil {
		return "", errValidation(err.Error())
	}

	var rawTok string
	err = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var count int
		if err := conn.QueryRowContext(ctx, "SELECT count(*) FROM users").Scan(&count); err != nil {
			return err
		}
		if count > 0 {
			return errConflict("空间已经初始化")
		}
		uid := store.NewUUIDHex()
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO users(id,username,name,password,admin,created) VALUES (?,?,?,?,1,?)",
			uid, strings.ToLower(username), strings.TrimSpace(name), hashed, nowSec,
		); err != nil {
			return err
		}
		rawTok, err = newSessionToken()
		if err != nil {
			return err
		}
		_, err = conn.ExecContext(
			ctx,
			"INSERT INTO sessions VALUES (?,?,?)",
			crypto.DigestToken(rawTok), uid, nowSec+sessionTTLSec,
		)
		return err
	})
	return rawTok, err
}

// LoginAccount implements POST /api/login.
func (s *Service) LoginAccount(ctx context.Context, username, password, clientIP string, nowSec float64) (string, error) {
	if err := s.rateLimitOrError(ctx, "login", clientIP, 20, 900, nowSec); err != nil {
		return "", err
	}
	var rawTok string
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var uid, pwHash string
		qerr := conn.QueryRowContext(ctx, "SELECT id, password FROM users WHERE username=?", strings.ToLower(username)).Scan(&uid, &pwHash)
		if errors.Is(qerr, sql.ErrNoRows) || (qerr == nil && !crypto.PasswordOK(password, pwHash)) {
			return &DomainError{Status: 401, Detail: "账号或密码不正确"}
		}
		if qerr != nil {
			return qerr
		}
		var err error
		rawTok, err = newSessionToken()
		if err != nil {
			return err
		}
		_, err = conn.ExecContext(
			ctx,
			"INSERT INTO sessions VALUES (?,?,?)",
			crypto.DigestToken(rawTok), uid, nowSec+sessionTTLSec,
		)
		return err
	})
	return rawTok, err
}

// JoinAccount implements POST /api/join.
func (s *Service) JoinAccount(ctx context.Context, username, password, name, inviteToken, clientIP string, nowSec float64) (string, error) {
	if err := s.rateLimitOrError(ctx, "join", clientIP, 20, 900, nowSec); err != nil {
		return "", err
	}
	hashed, err := crypto.PasswordHash(password, 10)
	if err != nil {
		return "", errValidation(err.Error())
	}
	lowerUser := strings.ToLower(username)
	var rawTok string
	err = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var one int
		invErr := conn.QueryRowContext(
			ctx,
			"SELECT 1 FROM invites WHERE token=? AND used=0 AND expires>?",
			crypto.DigestToken(inviteToken), nowSec,
		).Scan(&one)
		var count int
		_ = conn.QueryRowContext(ctx, "SELECT count(*) FROM users").Scan(&count)
		if errors.Is(invErr, sql.ErrNoRows) || count != 1 {
			return errForbidden("邀请已失效或空间已满")
		}
		if invErr != nil {
			return invErr
		}
		if err := conn.QueryRowContext(ctx, "SELECT 1 FROM users WHERE username=?", lowerUser).Scan(&one); err == nil {
			return errConflict("这个账号已经存在")
		} else if !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		uid := store.NewUUIDHex()
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO users(id,username,name,password,created) VALUES (?,?,?,?,?)",
			uid, lowerUser, strings.TrimSpace(name), hashed, nowSec,
		); err != nil {
			return err
		}
		if _, err := conn.ExecContext(ctx, "UPDATE invites SET used=1"); err != nil {
			return err
		}
		rawTok, err = newSessionToken()
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO sessions VALUES (?,?,?)",
			crypto.DigestToken(rawTok), uid, nowSec+sessionTTLSec,
		); err != nil {
			return err
		}
		return store.InsertNoticeTx(ctx, conn, "system", "你们的双人空间已开启", "", uid, "", "", nowSec)
	})
	return rawTok, err
}

// ── Auto-Ledger (app/auto_ledger.py port) ────────────────────────────────

var (
	ledgerCategories = map[string]bool{
		"餐饮": true, "交通": true, "旅行": true, "礼物": true, "生活": true, "娱乐": true, "其他": true,
	}
	ledgerPayModes = map[string]bool{
		"normal": true, "meituan_daifu": true, "taobao_daifu": true, "douyin_daifu": true, "other_daifu": true,
	}
	ledgerPayLabels = map[string]string{
		"normal":        "",
		"meituan_daifu": "美团代付",
		"taobao_daifu":  "淘宝帮付",
		"douyin_daifu":  "抖音帮付",
		"other_daifu":   "好友代付",
	}
	ledgerCategoryKeywords = []struct {
		cat string
		kws []string
	}{
		{"餐饮", []string{"外卖", "美团外卖", "饿了么", "奶茶", "咖啡", "瑞幸", "星巴克", "霸王茶姬", "喜茶",
			"蜜雪", "麦当劳", "肯德基", "汉堡", "火锅", "烧烤", "烤肉", "餐厅", "饭店", "食堂",
			"面馆", "小吃", "水果", "生鲜", "盒马", "叮咚", "零食", "蛋糕", "甜品", "早餐", "午餐", "晚餐", "夜宵"}},
		{"交通", []string{"滴滴", "高德打车", "打车", "出租车", "地铁", "公交", "高铁", "火车", "12306", "机票",
			"航空", "加油", "充电桩", "停车", "高速", "过路费", "单车", "哈啰", "青桔"}},
		{"旅行", []string{"酒店", "民宿", "携程", "去哪儿", "飞猪", "同程", "景区", "门票", "旅游", "度假"}},
		{"礼物", []string{"鲜花", "花店", "口红", "香水", "首饰", "项链", "手链", "戒指", "礼物", "礼品", "盲盒", "玩偶", "纪念"}},
		{"娱乐", []string{"电影", "猫眼", "淘票票", "演出", "演唱会", "KTV", "密室", "剧本杀", "游乐", "Steam", "游戏", "会员", "VIP", "视频"}},
		{"生活", []string{"超市", "便利店", "全家", "7-11", "罗森", "屈臣氏", "水费", "电费", "燃气", "物业", "话费",
			"宽带", "房租", "日用", "纸巾", "洗衣", "药房", "药店", "医院", "淘宝", "天猫", "京东", "拼多多", "抖音商城", "服饰", "鞋"}},
	}

	nonOrderCharRe   = regexp.MustCompile(`[^0-9A-Za-z_-]+`)
	wsCollapseRe     = regexp.MustCompile(`\s+`)
	ledgerOrderPats  = []*regexp.Regexp{
		regexp.MustCompile(`(?:订单编号|订单号|交易单号|商户单号|支付单号|流水号|单号)\s*[:：#]?\s*([A-Za-z0-9_-]{6,48})`),
		regexp.MustCompile(`\b((?:420000|20\d{2})\d{12,26})\b`),
	}
	ledgerAmountPats = []*regexp.Regexp{
		regexp.MustCompile(`(?:实付|实付款|合计|总计|支付金额|付款金额|代付金额|帮付金额|消费|支出|金额)\s*[:：]?\s*[¥￥]?\s*(\d{1,8}(?:\.\d{1,2})?)`),
		regexp.MustCompile(`[¥￥]\s*(\d{1,8}(?:\.\d{1,2})?)`),
		regexp.MustCompile(`(\d{1,8}(?:\.\d{1,2})?)\s*元`),
	}
	ledgerItemPats = []*regexp.Regexp{
		regexp.MustCompile(`(?:商品名称|商品信息|商品|购买内容|购买商品|订单内容|菜品|宝贝)\s*[:：]\s*([^\n\r]{2,120})`),
	}
	ledgerMerchantPats = []*regexp.Regexp{
		regexp.MustCompile(`(?:收款方|商户全称|商户名称|商户|店铺名称|店铺|门店|付款给|向)\s*[:：]?\s*([^\n\r,，。；;]{2,60})`),
	}
)

// AutoLedgerInput mirrors app/record_routes.py:AutoLedgerInput.
type AutoLedgerInput struct {
	Amount     float64
	Category   string
	Date       string
	Content    string
	OrderNo    string
	Merchant   string
	ItemName   string
	SourceApp  string
	PayMode    string
	DaifuRole  string
	Scope      string
	OccurredAt *float64
	ClientID   string
}

func normalizeOrderNo(raw string) string {
	s := nonOrderCharRe.ReplaceAllString(strings.TrimSpace(raw), "")
	if len(s) < 6 {
		return ""
	}
	if len(s) > 80 {
		s = s[:80]
	}
	return s
}

func inferLedgerCategory(text, payMode string) string {
	hay := strings.TrimSpace(text)
	for _, entry := range ledgerCategoryKeywords {
		for _, kw := range entry.kws {
			if strings.Contains(hay, kw) {
				return entry.cat
			}
		}
	}
	if payMode == "meituan_daifu" {
		return "餐饮"
	}
	if payMode == "taobao_daifu" || payMode == "douyin_daifu" {
		return "生活"
	}
	return "其他"
}

func containsAny(s string, subs ...string) bool {
	for _, sub := range subs {
		if strings.Contains(s, sub) {
			return true
		}
	}
	return false
}

func detectPayMode(text, sourceApp string) (string, string) {
	app := strings.ToLower(sourceApp)
	if !containsAny(text, "代付", "帮付", "帮我付", "帮TA付", "帮ta付", "找人付", "请好友付") {
		return "normal", ""
	}
	role := "payer"
	if containsAny(text, "请好友", "帮我付", "找人付", "等待好友付款", "已发送代付") {
		role = "requester"
	}
	if strings.Contains(text, "美团") || strings.Contains(app, "meituan") {
		return "meituan_daifu", role
	}
	if containsAny(text, "淘宝", "天猫", "淘特") || strings.Contains(app, "taobao") || strings.Contains(app, "tmall") {
		return "taobao_daifu", role
	}
	if containsAny(text, "抖音", "抖店") || strings.Contains(app, "douyin") || strings.Contains(app, "aweme") {
		return "douyin_daifu", role
	}
	return "other_daifu", role
}

func buildLedgerContent(merchant, itemName, payMode, daifuRole, orderNo, fallbackContent string) string {
	if trimmed := strings.TrimSpace(fallbackContent); trimmed != "" {
		return truncateRunes(trimmed, 20000)
	}
	parts := make([]string, 0, 3)
	if label := ledgerPayLabels[payMode]; label != "" {
		switch daifuRole {
		case "payer":
			parts = append(parts, "["+label+"·帮TA付]")
		case "requester":
			parts = append(parts, "["+label+"·请TA付]")
		default:
			parts = append(parts, "["+label+"]")
		}
	}
	switch {
	case merchant != "" && itemName != "" && !strings.Contains(merchant, itemName):
		parts = append(parts, merchant+" · "+itemName)
	case itemName != "":
		parts = append(parts, itemName)
	case merchant != "":
		parts = append(parts, merchant)
	}
	if len(parts) == 0 && orderNo != "" {
		tail := orderNo
		if len(tail) > 8 {
			tail = tail[len(tail)-8:]
		}
		parts = append(parts, "订单 "+tail)
	}
	return truncateRunes(strings.Join(parts, " "), 20000)
}

func round2(v float64) float64 {
	return math.RoundToEven(v*100) / 100
}

func makeLedgerDedupKey(dateStr string, amount float64, orderNo, merchant, itemName, payMode string) string {
	cents := int64(math.RoundToEven(amount * 100))
	normOrder := normalizeOrderNo(orderNo)
	var raw string
	if normOrder != "" {
		raw = "ord:" + normOrder
	} else {
		sig := wsCollapseRe.ReplaceAllString(strings.ToLower(merchant+"|"+itemName+"|"+payMode), "")
		sig = truncateRunes(sig, 120)
		raw = fmt.Sprintf("fp:%s|%d|%s", dateStr, cents, sig)
	}
	sum := sha1.Sum([]byte(raw))
	return hex.EncodeToString(sum[:])[:32]
}

// ParseAutoLedger implements POST /api/ledger/parse.
func (s *Service) ParseAutoLedger(ctx context.Context, rawText, sourceApp string, nowSec float64) (map[string]any, error) {
	text := strings.TrimSpace(rawText)
	if text == "" {
		return map[string]any{"matched": false}, nil
	}
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	today := time.Unix(0, int64(nowSec*1e9)).In(resolveSpaceLocation(space)).Format("2006-01-02")

	var amount float64
	foundAmt := false
	for _, pat := range ledgerAmountPats {
		if m := pat.FindStringSubmatch(text); m != nil {
			if v, perr := strconv.ParseFloat(m[1], 64); perr == nil {
				v = round2(v)
				if v > 0 && v <= 100000000 {
					amount = v
					foundAmt = true
					break
				}
			}
		}
	}
	if !foundAmt {
		return map[string]any{"matched": false}, nil
	}

	orderNo := ""
	for _, pat := range ledgerOrderPats {
		if m := pat.FindStringSubmatch(text); m != nil {
			if cand := normalizeOrderNo(m[1]); cand != "" {
				orderNo = cand
				break
			}
		}
	}
	itemName := ""
	for _, pat := range ledgerItemPats {
		if m := pat.FindStringSubmatch(text); m != nil {
			itemName = truncateRunes(strings.TrimSpace(m[1]), 200)
			break
		}
	}
	merchant := ""
	for _, pat := range ledgerMerchantPats {
		if m := pat.FindStringSubmatch(text); m != nil {
			cand := truncateRunes(strings.TrimSpace(m[1]), 120)
			if cand != "" && cand != orderNo {
				merchant = cand
				break
			}
		}
	}
	payMode, daifuRole := detectPayMode(text, sourceApp)
	appNorm := truncateRunes(strings.ToLower(strings.TrimSpace(sourceApp)), 64)
	if appNorm == "" {
		switch {
		case strings.Contains(text, "美团"):
			appNorm = "meituan"
		case strings.Contains(text, "淘宝") || strings.Contains(text, "天猫"):
			appNorm = "taobao"
		case strings.Contains(text, "抖音"):
			appNorm = "douyin"
		case strings.Contains(text, "支付宝"):
			appNorm = "alipay"
		case strings.Contains(text, "微信"):
			appNorm = "wechat"
		default:
			appNorm = "text"
		}
	}
	category := inferLedgerCategory(merchant+" "+itemName+" "+text, payMode)
	content := buildLedgerContent(merchant, itemName, payMode, daifuRole, orderNo, "")
	return map[string]any{
		"matched":     true,
		"amount":      amount,
		"category":    category,
		"date":        today,
		"order_no":    orderNo,
		"merchant":    merchant,
		"item_name":   itemName,
		"source_app":  appNorm,
		"pay_mode":    payMode,
		"daifu_role":  daifuRole,
		"content":     content,
	}, nil
}

func (s *Service) findDuplicateLedgerTx(
	ctx context.Context,
	conn *sql.Conn,
	amount float64,
	dateStr, orderNo, dedupKey, merchant, itemName, payMode string,
	occurredAt float64,
	authorID, scope string,
) (*store.RecordRow, string, error) {
	normOrder := normalizeOrderNo(orderNo)
	cents := int64(math.RoundToEven(amount * 100))

	rows, err := conn.QueryContext(
		ctx,
		`SELECT id, kind, author, body, created, updated, deleted, published, client_id
		 FROM records WHERE kind='ledger' AND deleted IS NULL ORDER BY created DESC LIMIT 300`,
	)
	if err != nil {
		return nil, "", err
	}
	defer rows.Close()

	var candidates []store.RecordRow
	for rows.Next() {
		var r store.RecordRow
		if err := rows.Scan(&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated, &r.Deleted, &r.Published, &r.ClientID); err != nil {
			return nil, "", err
		}
		candidates = append(candidates, r)
	}
	if err := rows.Err(); err != nil {
		return nil, "", err
	}

	curMerchant := strings.ToLower(strings.TrimSpace(merchant))
	curItem := strings.ToLower(strings.TrimSpace(itemName))
	for i := range candidates {
		row := &candidates[i]
		var body map[string]any
		if json.Unmarshal([]byte(row.Body), &body) != nil || body == nil {
			continue
		}
		rowScope := stringOrEmpty(body["scope"])
		if rowScope == "" {
			rowScope = "shared"
		}
		if rowScope == "personal" && authorID != "" && row.Author != authorID {
			continue
		}
		existingOrder := normalizeOrderNo(stringOrEmpty(body["order_no"]))
		if normOrder != "" && existingOrder != "" && normOrder == existingOrder {
			return row, "order_no", nil
		}
		if dedupKey != "" && stringOrEmpty(body["dedup_key"]) == dedupKey {
			return row, "dedup_key", nil
		}
		if scope != rowScope && authorID != "" && row.Author != authorID {
			continue
		}
		exAmt, ok := strictFiniteFloat(body["amount"])
		if !ok {
			continue
		}
		if int64(math.RoundToEven(exAmt*100)) != cents {
			continue
		}
		if math.Abs(row.Created-occurredAt) > 180.0 {
			continue
		}
		if bd := stringOrEmpty(body["date"]); bd != "" && dateStr != "" && bd != dateStr {
			continue
		}
		exAuto := isTruthy(body["auto_captured"])
		exMode := stringOrEmpty(body["pay_mode"])
		if exMode == "" {
			exMode = "normal"
		}
		exMerchant := strings.ToLower(strings.TrimSpace(stringOrEmpty(body["merchant"])))
		exItem := strings.ToLower(strings.TrimSpace(stringOrEmpty(body["item_name"])))
		sameDaifu := (payMode != "normal" && exMode == payMode) ||
			(payMode != "normal" && exAuto) ||
			(exMode != "normal" && (orderNo != "" || merchant != "" || itemName != ""))
		sameSubject := (curMerchant != "" && exMerchant != "" && (strings.Contains(exMerchant, curMerchant) || strings.Contains(curMerchant, exMerchant))) ||
			(curItem != "" && exItem != "" && (strings.Contains(exItem, curItem) || strings.Contains(curItem, exItem))) ||
			(existingOrder == "" && normOrder != "" && exAuto) ||
			(existingOrder != "" && normOrder == "" && exAuto)
		if sameDaifu || sameSubject {
			return row, "time_window", nil
		}
	}
	return nil, "", nil
}

func (s *Service) enrichExistingLedgerTx(
	ctx context.Context,
	conn *sql.Conn,
	row *store.RecordRow,
	orderNo, merchant, itemName, payMode, daifuRole string,
	nowSec float64,
) (bool, error) {
	var body map[string]any
	if json.Unmarshal([]byte(row.Body), &body) != nil || body == nil {
		return false, nil
	}
	changed := false
	normOrder := normalizeOrderNo(orderNo)
	if normOrder != "" && normalizeOrderNo(stringOrEmpty(body["order_no"])) == "" {
		body["order_no"] = normOrder
		amt, _ := strictFiniteFloat(body["amount"])
		body["dedup_key"] = makeLedgerDedupKey(stringOrEmpty(body["date"]), amt, normOrder, "", "", "normal")
		changed = true
	}
	if merchant != "" && strings.TrimSpace(stringOrEmpty(body["merchant"])) == "" {
		body["merchant"] = truncateRunes(merchant, 120)
		changed = true
	}
	if itemName != "" && strings.TrimSpace(stringOrEmpty(body["item_name"])) == "" {
		body["item_name"] = truncateRunes(itemName, 200)
		changed = true
	}
	exMode := stringOrEmpty(body["pay_mode"])
	if exMode == "" {
		exMode = "normal"
	}
	if payMode != "normal" && exMode == "normal" {
		body["pay_mode"] = payMode
		if daifuRole != "" {
			body["daifu_role"] = daifuRole
		}
		changed = true
	}
	if changed {
		pm := stringOrEmpty(body["pay_mode"])
		if pm == "" {
			pm = "normal"
		}
		newContent := buildLedgerContent(
			stringOrEmpty(body["merchant"]),
			stringOrEmpty(body["item_name"]),
			pm,
			stringOrEmpty(body["daifu_role"]),
			stringOrEmpty(body["order_no"]),
			"",
		)
		oldContent := strings.TrimSpace(stringOrEmpty(body["content"]))
		if newContent != "" && len([]rune(newContent)) > len([]rune(oldContent)) {
			body["content"] = newContent
		}
		encoded, err := marshalCompactNoEscape(body)
		if err != nil {
			return false, err
		}
		if _, err := conn.ExecContext(ctx, "UPDATE records SET body=?, updated=? WHERE id=?", encoded, nowSec, row.ID); err != nil {
			return false, err
		}
		if err := store.BumpSharedTx(ctx, conn, false); err != nil {
			return false, err
		}
	}
	return changed, nil
}

// CreateAutoLedger implements POST /api/ledger/auto.
func (s *Service) CreateAutoLedger(ctx context.Context, user store.UserRow, in AutoLedgerInput, nowSec float64) (map[string]any, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	today := time.Unix(0, int64(nowSec*1e9)).In(resolveSpaceLocation(space)).Format("2006-01-02")
	dateStr := strings.TrimSpace(in.Date)
	if dateStr == "" {
		dateStr = today
	}
	if len(dateStr) != 10 {
		return nil, errValidation("日期格式不正确")
	}
	if _, err := time.Parse("2006-01-02", dateStr); err != nil {
		return nil, errValidation("日期格式不正确")
	}

	amount := round2(in.Amount)
	normOrder := normalizeOrderNo(in.OrderNo)
	payMode := strings.ToLower(strings.TrimSpace(in.PayMode))
	if !ledgerPayModes[payMode] {
		payMode = "normal"
	}
	daifuRole := strings.ToLower(strings.TrimSpace(in.DaifuRole))
	if daifuRole != "payer" && daifuRole != "requester" {
		daifuRole = ""
	}
	scope := "shared"
	if strings.ToLower(strings.TrimSpace(in.Scope)) == "personal" {
		scope = "personal"
	}
	merchant := truncateRunes(strings.TrimSpace(in.Merchant), 120)
	itemName := truncateRunes(strings.TrimSpace(in.ItemName), 200)
	category := strings.TrimSpace(in.Category)
	if !ledgerCategories[category] {
		category = inferLedgerCategory(merchant+" "+itemName+" "+in.Content, payMode)
	}
	content := buildLedgerContent(merchant, itemName, payMode, daifuRole, normOrder, in.Content)
	dedupKey := makeLedgerDedupKey(dateStr, amount, normOrder, merchant, itemName, payMode)
	occurredAt := nowSec
	if in.OccurredAt != nil {
		occurredAt = *in.OccurredAt
	}
	srcApp := truncateRunes(strings.ToLower(strings.TrimSpace(in.SourceApp)), 64)

	var resp map[string]any
	err = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		if in.ClientID != "" {
			var existing store.RecordRow
			qerr := conn.QueryRowContext(
				ctx,
				`SELECT id, kind, author, body, created, updated, deleted, published, client_id
				 FROM records WHERE author=? AND client_id=?`,
				user.ID, in.ClientID,
			).Scan(&existing.ID, &existing.Kind, &existing.Author, &existing.Body, &existing.Created, &existing.Updated, &existing.Deleted, &existing.Published, &existing.ClientID)
			if qerr == nil {
				decodedRaw, bodyMap, err := s.decodeBody(existing.ID, existing.Kind, existing.Body)
				if err != nil {
					return err
				}
				item, err := s.serializeMainRecord(existing, decodedRaw, bodyMap, user.ID, emptyRelatedData())
				if err != nil {
					return err
				}
				resp = map[string]any{"duplicate": true, "reason": "client_id", "enriched": false, "record": item}
				return nil
			} else if !errors.Is(qerr, sql.ErrNoRows) {
				return qerr
			}
		}

		dupRow, reason, err := s.findDuplicateLedgerTx(
			ctx, conn, amount, dateStr, normOrder, dedupKey, merchant, itemName, payMode, occurredAt, user.ID, scope,
		)
		if err != nil {
			return err
		}
		if dupRow != nil {
			enriched, err := s.enrichExistingLedgerTx(ctx, conn, dupRow, normOrder, merchant, itemName, payMode, daifuRole, nowSec)
			if err != nil {
				return err
			}
			refreshed, err := store.GetRecordTx(ctx, conn, dupRow.ID)
			if err != nil {
				return err
			}
			decodedRaw, bodyMap, err := s.decodeBody(refreshed.ID, refreshed.Kind, refreshed.Body)
			if err != nil {
				return err
			}
			item, err := s.serializeMainRecord(*refreshed, decodedRaw, bodyMap, user.ID, emptyRelatedData())
			if err != nil {
				return err
			}
			resp = map[string]any{"duplicate": true, "reason": reason, "enriched": enriched, "record": item}
			return nil
		}

		body := map[string]any{
			"amount":        model.JSONFloat(amount),
			"category":      category,
			"date":          dateStr,
			"content":       content,
			"auto_captured": true,
			"dedup_key":     dedupKey,
			"media":         []string{},
		}
		if normOrder != "" {
			body["order_no"] = normOrder
		}
		if merchant != "" {
			body["merchant"] = merchant
		}
		if itemName != "" {
			body["item_name"] = itemName
		}
		if srcApp != "" {
			body["source_app"] = srcApp
		}
		if payMode != "normal" {
			body["pay_mode"] = payMode
		}
		if daifuRole != "" {
			body["daifu_role"] = daifuRole
		}
		if scope == "personal" {
			body["scope"] = "personal"
		}
		encoded, err := marshalCompactNoEscape(body)
		if err != nil {
			return err
		}
		rid := store.NewUUIDHex()
		var cidArg any
		if in.ClientID != "" {
			cidArg = in.ClientID
		}
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,?)",
			rid, "ledger", user.ID, encoded, nowSec, nowSec, nowSec, cidArg,
		); err != nil {
			return err
		}
		if scope == "shared" {
			ex := noticeExcerpt(content, 30)
			title := "对方记了一笔"
			if ex != "" {
				title = "对方记了一笔：" + ex
			}
			if err := store.InsertNoticeTx(ctx, conn, "activity", title, rid, user.ID, "", "", nowSec); err != nil {
				return err
			}
		}
		createdRow, err := store.GetRecordTx(ctx, conn, rid)
		if err != nil {
			return err
		}
		item, err := s.serializeMainRecord(*createdRow, json.RawMessage(encoded), body, user.ID, emptyRelatedData())
		if err != nil {
			return err
		}
		resp = map[string]any{"duplicate": false, "reason": "", "enriched": false, "record": item}
		return nil
	})
	return resp, err
}
