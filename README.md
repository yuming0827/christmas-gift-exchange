# 聖誕注音交換禮物抽籤所（可重複使用多場次版）｜5 分鐘免費上線指南

部署一次即可永久重複使用！每次都能線上開新局、設定許願截止日期，參加者送出許願後可同時擁有「**專屬免密碼查詢連結**」與「**暱稱＋4 位數密碼**」兩種領取任務卡的方式。

## 步驟 1：建立免費 Supabase 資料庫（約 2 分鐘）

1. 前往 [Supabase](https://supabase.com/) 建立一個免費專案。
2. 點左側 **SQL Editor** → **New query**，將 `supabase_setup.sql` 全文貼上並點擊 **Run**。
3. 點左側 **Project Settings** → **API**，記下 **Project URL** 與 **anon public / Publishable key**。

## 步驟 2：填入雲端金鑰並免費部署（約 2 分鐘）

1. 打開 `index.html`，在 `<script>` 最上方的 `SUPABASE_CONFIG` 填入你的 Project URL 與 Anon Key：
   ```js
   const SUPABASE_CONFIG = {
     url: "貼上你的 Project URL",
     anonKey: "貼上你的 anon public key"
   };
   ```
2. 存檔後將資料夾拖曳到 **[Netlify Drop](https://app.netlify.com/drop)**、**[Vercel](https://vercel.com/)** 或 **[Cloudflare Pages](https://pages.cloudflare.com/)** 即可免費取得永久 HTTPS 網址。

## 步驟 3：每次開新局怎麼用？

1. 打開你的網站，切到「**主辦人開新局**」，輸入活動名稱、**許願截止日期時間**、群組通關密碼與主辦人密碼。
2. 建立完成後按「**複製群組邀請文案**」，貼到 LINE / Messenger 群組（連結已自動帶入 `?event=活動代碼`）。
3. 大家送出許願後，畫面會立刻產出一條**專屬免密碼查詢連結**（`?event=代碼&claim=查詢碼`），存起來點開就能免輸入密碼直接看任務卡；忘了存連結也能改用「暱稱＋4 位數密碼」領取。
4. 截止時間一到，許願表單自動鎖定並**自動抽籤**（至少 3 人；主辦人也可在後台提前手動抽籤或調整截止日）。大家打開當初的專屬連結就能看任務卡，交換當天拆完禮物再按「揭曉所有願望」即可解鎖大揭曉牆！

> Supabase 免費專案連續 7 天沒有請求會暫停。`.github/workflows/keep-supabase-awake.yml` 每 3 天自動查詢一次資料庫讓它保持運作（GitHub 會在 repo 60 天沒有更新時停用排程，屆時到 Actions 頁面重新啟用即可）。
