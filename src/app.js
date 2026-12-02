const puppeteer = require("puppeteer");
const fs = require("fs");
const yaml = require("js-yaml");
const path = require("path");

// Load configuration
const configPath = path.resolve(__dirname, "..", "config.yaml");
const config = yaml.load(fs.readFileSync(configPath, "utf8"));

// Helper function for timestamped logging
const log = (msg) => {
  // .toISOString() always returns UTC (Z)
  // We'll slice it to make it look like: [2026-03-27 14:30:00]
  const now = new Date().toISOString().replace("T", " ").split(".")[0];
  console.log(`[${now}] ${msg}`);
};

(async () => {
  log("🚀 Starting TMB Import (Persistent Session Mode)...");

  // Force the process to exit if it hangs for more than 5 minutes
  const timeoutId = setTimeout(() => {
    log("⏰ ERROR: Script timed out after 5 minutes. Force closing...");
    process.exit(1);
  }, 300000);

  const browser = await puppeteer.launch({
    executablePath: "/usr/bin/chromium-browser",
    headless: "new",
    userDataDir: "./user_data",
    protocolTimeout: 240000, // 4 minutes
    pipe: true, // Use pipes instead of WebSockets for more stability in Docker
    args: [
      "--no-sandbox",
      "--disable-setuid-sandbox",
      "--disable-dev-shm-usage",
      "--disable-blink-features=AutomationControlled",
      "--disable-gpu", // Less overhead on your OptiPlex
      "--no-first-run",
      "--user-agent=Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36",
    ],
  });

  const page = await browser.newPage();

  await page.evaluateOnNewDocument(() => {
    Object.defineProperty(navigator, "webdriver", { get: () => false });
  });

  await page.evaluateOnNewDocument(() => {
    const originalLocalStorage = window.localStorage;
    Object.defineProperty(window, "localStorage", {
      get: () => originalLocalStorage,
      configurable: false,
      enumerable: true,
    });
  });

  log("🌐 Checking Discord session...");
  await page.goto("https://discord.com/login", { waitUntil: "networkidle2" });

  const isLoginPage = page.url().includes("login");

  if (isLoginPage) {
    log("💉 Session expired or not found. Injecting Token...");
    await page.evaluate((token) => {
      localStorage.clear();
      localStorage.setItem("token", `"${token}"`);
    }, config.DISCORD_TOKEN);

    await new Promise((r) => setTimeout(r, 2000));
    await page.reload({ waitUntil: "networkidle2" });
  } else {
    log("✅ Already logged in via persistent user_data.");
  }

  log("🎯 Navigating to ThatsMyBis...");
  await page.goto("https://thatsmybis.com/", { waitUntil: "networkidle2" });

  // TMB's login markup has changed over time (was `img.discord-link`, now an
  // anchor to /auth/discord). Prefer the href when present, and fall back to
  // the OAuth entry point directly so a markup change cannot silently skip
  // login and land us on the login page later.
  const loginHref = await page.evaluate(() => {
    const legacy = document.querySelector("img.discord-link");
    if (legacy) return "legacy";
    const anchor = document.querySelector('a[href*="/auth/discord"]');
    return anchor ? anchor.getAttribute("href") : null;
  });

  if (loginHref) {
    if (loginHref === "legacy") {
      log("🖱 Clicking Discord Login (legacy markup)...");
      await (await page.$("img.discord-link")).click();
    } else {
      log(`🖱 Following Discord Login: ${loginHref}`);
      await page.goto(loginHref, { waitUntil: "networkidle2" });
    }
  } else {
    log("ℹ️ No login link found - assuming an existing TMB session.");
  }

  try {
    await page.waitForSelector('button[type="button"]', { timeout: 5000 });
    const buttons = await page.$$('button[type="button"]');
    for (let button of buttons) {
      const text = await page.evaluate((el) => el.textContent, button);
      if (text.includes("Authorize")) {
        log("✅ Clicking Discord 'Authorize'...");
        await button.click();
        break;
      }
    }
  } catch (e) {
    log("ℹ️ No 'Authorize' button - proceeding.");
  }

  await page.waitForNavigation({ waitUntil: "networkidle2" }).catch(() => {});

  if (config.EXPORT_DATA_URL) {
    log(`📥 Fetching Data: ${config.EXPORT_DATA_URL}`);
    await page.goto(config.EXPORT_DATA_URL, { waitUntil: "networkidle2" });
    const dataBody = await page.$("body");
    const dataJson = await page.evaluate((el) => el.innerText, dataBody);

    try {
      // A login page parses as HTML, not JSON. Fail loudly with the reason
      // instead of throwing a bare "Unexpected token <".
      if (dataJson.trim().startsWith("<")) {
        throw new Error(
          `export did not return JSON (got HTML - not authenticated?). Current URL: ${page.url()}`
        );
      }
      const jsonObj = JSON.parse(dataJson);
      await fs.promises.writeFile(
        "temp/tmb-data.json",
        JSON.stringify({
          data: jsonObj,
          imported: new Date().toISOString(),
        }),
      );
      log("💾 saved tmb-data.json");
    } catch (err) {
      await page.screenshot({ path: "temp/error-debug.png" });
      log("❌ Failed to parse JSON. Check temp/error-debug.png");
      throw err;
    }
  }

  if (config.EXPORT_ITEMS_URL) {
    log("📥 Fetching Items CSV...");
    await page.goto(config.EXPORT_ITEMS_URL, { waitUntil: "networkidle2" });
    const itemsBody = await page.$("body");
    const itemsCsv = await page.evaluate((el) => el.innerText, itemsBody);
    await fs.promises.writeFile("temp/tmb-items.csv", itemsCsv);
    log("💾 saved tmb-items.csv");
  }

  log("🏁 Done. Closing browser.");

  // Clean up
  await browser.close();
  clearTimeout(timeoutId);

  log("👋 Process finished successfully.");
  process.exit(0); // Force exit to prevent hanging on the watchdog
})();
