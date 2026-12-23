"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const Db = require("../../src/client");
const { ensureSchema, needsDb } = require("../helpers/db");

let db;

test.before(async () => {
  if (!process.env.TEST_DATABASE_URL) return;
  db = new Db(process.env.TEST_DATABASE_URL);
  await db.waitUntilReady();
  await ensureSchema(db.pool);
});

test.after(async () => {
  if (db) await db.close();
});

test.beforeEach(async () => {
  if (!db) return;
  await db.pool.query(
    "TRUNCATE lean.price_history, lean.listings, lean.scrape_runs, lean.saved_searches RESTART IDENTITY CASCADE",
  );
});

const SEARCH_A = {
  searchKey: "/pretraga?category_id=23",
  name: "Apartments",
  url: "https://olx.ba/pretraga?category_id=23",
};
const SEARCH_B = {
  searchKey: "/pretraga?category_id=26",
  name: "Houses",
  url: "https://olx.ba/pretraga?category_id=26",
};

function card(articleId, price = 100000) {
  return {
    articleId,
    url: `https://olx.ba/artikal/${articleId}/example`,
    title: `Listing ${articleId}`,
    sqm: 50,
    rooms: "2",
    price,
    pricePresent: true,
    isRent: false,
    categoryId: 23,
    propertyType: "apartments",
  };
}

async function commit(search, cards) {
  await db.registerSavedSearch(search);
  const runId = await db.startRun(search.searchKey);
  await db.commitSearchIngestion({
    runId,
    search,
    cards,
    run: { status: "ok", isComplete: true, pages: 1, cards: cards.length },
  });
  return runId;
}

async function listing(articleId) {
  const { rows } = await db.pool.query(
    `SELECT search_keys, price, deal, closed_at, closing_price
       FROM lean.listings WHERE article_id = $1`,
    [articleId],
  );
  return rows[0];
}

needsDb(
  "lean membership drops only the search that stopped returning a listing",
  async () => {
    await commit(SEARCH_A, [card(9101)]);
    await commit(SEARCH_B, [card(9101)]);
    assert.deepEqual(
      (await listing(9101)).search_keys.slice().sort(),
      [SEARCH_A.searchKey, SEARCH_B.searchKey].sort(),
    );

    await commit(SEARCH_A, []);
    const shared = await listing(9101);
    assert.deepEqual(shared.search_keys, [SEARCH_B.searchKey]);
    assert.equal(shared.closed_at, null);

    await commit(SEARCH_B, []);
    const closed = await listing(9101);
    assert.deepEqual(closed.search_keys, []);
    assert.ok(closed.closed_at);
    assert.equal(closed.closing_price, "100000.00");
  },
);

needsDb(
  "daily rentals keep their own deal and nightly price through exit",
  async () => {
    const nightly = {
      ...card(9110, 40),
      dealType: "daily_rent",
      categoryId: 2668,
      propertyType: "daily_rent",
    };
    await commit(SEARCH_A, [nightly]);
    const { rows } = await db.pool.query(
      `SELECT deal, price, ppm2, property_type, extra->'olx_category_id' AS category
         FROM lean.listings WHERE article_id = 9110`,
    );
    assert.deepEqual(rows[0], {
      deal: "daily_rent",
      price: "40.00",
      ppm2: null,
      property_type: "daily_rent",
      category: 2668,
    });

    // A declared "Iznajmljivanje" from details must not turn it into monthly rent.
    await db.enrichListings([
      {
        articleId: 9110,
        dealType: "daily_rent",
        price: 45,
        propertyType: "daily_rent",
      },
    ]);
    await commit(SEARCH_A, [{ ...nightly, price: 45 }]);
    assert.equal((await listing(9110)).deal, "daily_rent");

    await commit(SEARCH_A, []);
    const exit = await db.pool.query(
      `SELECT deal, property_type, price FROM lean.listing_lifecycle_events
        WHERE article_id = 9110 AND event_type = 'closed'`,
    );
    assert.deepEqual(exit.rows, [
      { deal: "daily_rent", property_type: "daily_rent", price: "45.00" },
    ]);
  },
);

needsDb("land priced per m² keeps its plot area and rate", async () => {
  await commit(SEARCH_A, [
    {
      ...card(9112, 144280),
      sqm: 3607,
      categoryId: 29,
      propertyType: "land",
      priceBasis: "per_sqm",
    },
  ]);
  const { rows } = await db.pool.query(
    `SELECT sqm, price, ppm2, extra->>'price_basis' AS basis
       FROM lean.listings WHERE article_id = 9112`,
  );
  assert.deepEqual(rows[0], {
    sqm: "3607.00",
    price: "144280.00",
    ppm2: 40,
    basis: "per_sqm",
  });
});

needsDb("details supply rooms that search cards leave out", async () => {
  await commit(SEARCH_A, [
    { ...card(9113), rooms: null },
    { ...card(9114), rooms: "3" },
  ]);
  await db.enrichListings([
    { articleId: 9113, dealType: "sale", price: 100000, rooms: "2" },
    { articleId: 9114, dealType: "sale", price: 100000, rooms: "2" },
  ]);
  const { rows } = await db.pool.query(
    "SELECT article_id::int AS id, rooms FROM lean.listings WHERE article_id IN (9113, 9114) ORDER BY 1",
  );
  assert.deepEqual(rows, [
    { id: 9113, rooms: "2" },
    { id: 9114, rooms: "3" },
  ]);
});

needsDb(
  "search cards refresh the property type when OLX moves a listing",
  async () => {
    await commit(SEARCH_A, [card(9111)]);
    await commit(SEARCH_A, [
      { ...card(9111), categoryId: 24, propertyType: "houses" },
    ]);
    // Cards without a category keep the type already known.
    await commit(SEARCH_A, [
      { ...card(9111), categoryId: undefined, propertyType: null },
    ]);
    const { rows } = await db.pool.query(
      "SELECT property_type FROM lean.listings WHERE article_id = 9111",
    );
    assert.equal(rows[0].property_type, "houses");
  },
);

needsDb(
  "lean price history keeps one search price per local date",
  async () => {
    await commit(SEARCH_A, [card(9102, 100000)]);
    await commit(SEARCH_A, [card(9102, 100000)]);
    await commit(SEARCH_A, [card(9102, 90000)]);
    await commit(SEARCH_A, [card(9102, 90000)]);

    const row = await listing(9102);
    assert.equal(row.price, "90000.00");
    assert.equal(row.deal, "sale");
    const history = await db.pool.query(
      "SELECT price, source FROM lean.price_history WHERE article_id = $1 ORDER BY id",
      [9102],
    );
    assert.deepEqual(history.rows, [{ price: "90000.00", source: "search" }]);
  },
);

needsDb(
  "lean neighborhood keeps an exact known source location ahead of pin fallback",
  async () => {
    await commit(SEARCH_A, [card(9107)]);
    await db.pool.query(
      `UPDATE lean.listings
          SET latitude=44.7839172,longitude=17.1629606,
              extra=extra || '{"location":"Laus 2"}'::jsonb
        WHERE article_id=9107`,
    );
    await commit(SEARCH_A, [card(9107)]);
    const result = await db.pool.query(
      "SELECT neighborhood FROM lean.listings WHERE article_id=9107",
    );
    assert.equal(result.rows[0].neighborhood, "Lauš 2");
  },
);

needsDb(
  "lean neighborhood pin fallback prefers a containing boundary, then the nearest within 5 km",
  async () => {
    const neighborhoodAt = async (latitude, longitude) => {
      await db.pool.query(
        "UPDATE lean.listings SET latitude=$2,longitude=$3 WHERE article_id=$1",
        [9108, latitude, longitude],
      );
      await commit(SEARCH_A, [card(9108)]);
      const result = await db.pool.query(
        "SELECT neighborhood FROM lean.listings WHERE article_id=9108",
      );
      return result.rows[0].neighborhood;
    };
    await commit(SEARCH_A, [card(9108)]);
    assert.equal(await neighborhoodAt(44.78554, 17.167138), "Lauš 2");
    // About 1 km outside the nearest boundary.
    assert.equal(await neighborhoodAt(44.853589, 17.248978), "Priječani");
    // Over 25 km from every boundary keeps the previous classification.
    assert.equal(await neighborhoodAt(44.5, 17.6), "Priječani");
  },
);

needsDb("lean records each scrape page manifest", async () => {
  await db.registerSavedSearch(SEARCH_A);
  const runId = await db.startRun(SEARCH_A.searchKey);
  await db.recordScrapePageManifest({
    runId,
    pageNumber: 1,
    requestUrl: "https://olx.ba/api/search?page=1",
    responseState: "malformed",
    expectedTotal: 3,
    expectedLastPage: 1,
    responsePage: 1,
    rawItemCount: 2,
    parsedItemCount: 1,
    duplicateItemCount: 1,
    parseRejections: [{ reason: "invalid_title" }],
    error: "one item rejected",
  });
  await db.recordScrapePageManifest({
    runId,
    pageNumber: 2,
    requestUrl: "https://olx.ba/api/search?page=2",
    responseState: "ok",
    expectedTotal: 2,
    expectedLastPage: 1,
    responsePage: 1,
    responsePerPage: 40,
    rawItemCount: 2,
    parsedItemCount: 2,
    isAuthoritative: true,
  });
  const pages = await db.pool.query(
    `SELECT page_number,response_state,parse_rejection_count,is_authoritative
       FROM lean.scrape_run_pages WHERE run_id=$1 ORDER BY page_number`,
    [runId],
  );
  assert.deepEqual(pages.rows, [
    {
      page_number: 1,
      response_state: "malformed",
      parse_rejection_count: 1,
      is_authoritative: false,
    },
    {
      page_number: 2,
      response_state: "ok",
      parse_rejection_count: 0,
      is_authoritative: true,
    },
  ]);
  const diagnostics = await db.pool.query(
    `SELECT count(*)::int AS count FROM lean.raw_api_responses
      WHERE run_id=$1 AND diagnostic->>'kind'='page_manifest'`,
    [runId],
  );
  assert.equal(diagnostics.rows[0].count, 1);
});

needsDb("lean closure is stable until a listing reappears", async () => {
  await commit(SEARCH_A, [card(9103, 125000)]);
  await commit(SEARCH_A, []);
  const firstClosure = await listing(9103);
  assert.ok(firstClosure.closed_at);
  assert.equal(firstClosure.closing_price, "125000.00");

  await db.closeUnseenListings([SEARCH_A.searchKey]);
  const stillClosed = await listing(9103);
  assert.deepEqual(stillClosed.closed_at, firstClosure.closed_at);
  assert.equal(stillClosed.closing_price, firstClosure.closing_price);

  await commit(SEARCH_A, [card(9103, 120000)]);
  const reopened = await listing(9103);
  assert.deepEqual(reopened.search_keys, [SEARCH_A.searchKey]);
  assert.equal(reopened.closed_at, null);
  assert.equal(reopened.closing_price, null);
  assert.equal(reopened.price, "120000.00");

  await commit(SEARCH_A, []);
  const events = await db.pool.query(
    `SELECT event_type, price, opened_at, occurred_at
       FROM lean.listing_lifecycle_events
      WHERE article_id = $1 ORDER BY occurred_at, id`,
    [9103],
  );
  assert.deepEqual(
    events.rows.map((event) => event.event_type),
    ["closed", "reopened", "closed"],
  );
  assert.deepEqual(
    events.rows.map((event) => event.price),
    ["125000.00", "120000.00", "120000.00"],
  );
  assert.ok(events.rows[0].opened_at);
  assert.deepEqual(events.rows[2].opened_at, events.rows[1].occurred_at);
});

needsDb("lean global closure records an exit only once", async () => {
  await commit(SEARCH_A, [card(9105)]);
  await db.closeUnseenListings([SEARCH_B.searchKey]);
  await db.closeUnseenListings([SEARCH_B.searchKey]);
  const events = await db.pool.query(
    `SELECT event_type FROM lean.listing_lifecycle_events
      WHERE article_id = $1`,
    [9105],
  );
  assert.deepEqual(events.rows, [{ event_type: "closed" }]);
});

needsDb(
  "searches dropped from the configuration retire until configured again",
  async () => {
    await commit(SEARCH_A, [card(9108)]);
    await commit(SEARCH_B, [card(9109)]);
    await db.closeUnseenListings([SEARCH_B.searchKey]);
    const retired = async () =>
      (
        await db.pool.query(
          `SELECT search_key FROM lean.saved_searches
            WHERE retired_at IS NOT NULL ORDER BY search_key`,
        )
      ).rows.map((row) => row.search_key);
    assert.deepEqual(await retired(), [SEARCH_A.searchKey]);
    await commit(SEARCH_A, [card(9108)]);
    assert.deepEqual(await retired(), []);
  },
);

needsDb(
  "lean history keeps the latest reported price per Banja Luka day",
  async () => {
    await commit(SEARCH_A, [card(9106, 125000)]);
    const earlier = Math.floor(Date.parse("2025-04-01T02:00:00Z") / 1000);
    const later = Math.floor(Date.parse("2025-04-01T18:00:00Z") / 1000);
    await db.enrichListings([
      {
        articleId: 9106,
        dealType: "sale",
        price: 124000,
        sqm: 60,
        apiPriceHistory: [
          { date: earlier, price: 126000 },
          { date: later, price: 124000 },
        ],
      },
    ]);
    const prices = await db.pool.query(
      `SELECT to_char(price_date,'YYYY-MM-DD') AS price_date,price,source
         FROM lean.price_history
      WHERE article_id=9106 AND source='api_price_history'`,
    );
    assert.deepEqual(prices.rows, [
      {
        price_date: "2025-04-01",
        price: "124000.00",
        source: "api_price_history",
      },
    ]);
  },
);

needsDb(
  "lean search keeps a deal that details derived from the declared ad kind",
  async () => {
    await commit(SEARCH_A, [card(9108, 3000)]);
    await db.enrichListings([
      {
        articleId: 9108,
        dealType: "rent",
        price: 3000,
        characteristics: { "vrsta-oglasa": "Iznajmljivanje" },
      },
    ]);
    await commit(SEARCH_A, [{ ...card(9108, 3000), dealType: "sale" }]);
    const row = await listing(9108);
    assert.equal(row.deal, "rent");
    assert.equal(row.price, "3000.00");
  },
);

needsDb("search cards without a category keep the known deal", async () => {
  const uncategorized = { categoryId: null, propertyType: null };
  await commit(SEARCH_A, [
    { ...card(9115, 45), dealType: "daily_rent", categoryId: 2668 },
    { ...card(9116), dealType: "sale" },
  ]);
  await commit(SEARCH_A, [
    { ...card(9115, 45), dealType: "sale", ...uncategorized },
    { ...card(9116, 900), dealType: "rent", ...uncategorized },
    { ...card(9117, 900), dealType: "rent", ...uncategorized },
  ]);
  assert.equal((await listing(9115)).deal, "daily_rent");
  assert.equal((await listing(9116)).deal, "sale");
  // Without a known deal, the listing type decides.
  assert.equal((await listing(9117)).deal, "rent");

  // A categorized card may change it.
  await commit(SEARCH_A, [{ ...card(9116, 900), dealType: "rent" }]);
  assert.equal((await listing(9116)).deal, "rent");
});

needsDb(
  "lean ingestion rolls back every write when finishing a run fails",
  async () => {
    await db.registerSavedSearch(SEARCH_A);
    const runId = await db.startRun(SEARCH_A.searchKey);
    await db.pool.query(`CREATE FUNCTION lean.test_reject_run_finish()
    RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.status <> 'running' THEN
        RAISE EXCEPTION 'forced test failure';
      END IF;
      RETURN NEW;
    END $$`);
    await db.pool.query(`CREATE TRIGGER test_reject_run_finish
    BEFORE UPDATE ON lean.scrape_runs
    FOR EACH ROW EXECUTE FUNCTION lean.test_reject_run_finish()`);
    try {
      await assert.rejects(
        db.commitSearchIngestion({
          runId,
          search: SEARCH_A,
          cards: [card(9104)],
          run: { status: "ok", isComplete: true, pages: 1, cards: 1 },
        }),
        /forced test failure/,
      );
      assert.equal(await listing(9104), undefined);
      const history = await db.pool.query(
        "SELECT count(*)::int AS n FROM lean.price_history WHERE article_id = 9104",
      );
      assert.equal(history.rows[0].n, 0);
      const run = await db.pool.query(
        "SELECT status, finished_at FROM lean.scrape_runs WHERE id = $1",
        [runId],
      );
      assert.equal(run.rows[0].status, "running");
      assert.equal(run.rows[0].finished_at, null);
    } finally {
      await db.pool.query(
        "DROP TRIGGER IF EXISTS test_reject_run_finish ON lean.scrape_runs",
      );
      await db.pool.query(
        "DROP FUNCTION IF EXISTS lean.test_reject_run_finish()",
      );
    }
  },
);

needsDb(
  "batch enrichment keeps listing facts and price histories isolated",
  async () => {
    await commit(SEARCH_A, [card(9201), card(9202), card(9203)]);
    await db.enrichListings([
      {
        articleId: 9201,
        dealType: "sale",
        price: 120000,
        sqm: 60,
        latitude: 44.7839172,
        longitude: 17.1629606,
        apiPriceHistory: [{ date: 1743523200, price: 120000 }],
      },
      {
        articleId: 9202,
        dealType: "rent",
        priceState: "unpriced",
        price: null,
      },
      { articleId: 9299, price: 99999 },
    ]);
    const { rows } = await db.pool.query(
      `SELECT article_id::int AS id, price, deal, sqm, ppm2, property_type,
            details_fetched_at IS NOT NULL AS detailed
       FROM lean.listings ORDER BY article_id`,
    );
    assert.deepEqual(rows, [
      {
        id: 9201,
        price: "120000.00",
        deal: "sale",
        sqm: "50.00",
        ppm2: 2400,
        property_type: "apartments",
        detailed: true,
      },
      {
        id: 9202,
        price: null,
        deal: "rent",
        sqm: "50.00",
        ppm2: null,
        property_type: "apartments",
        detailed: true,
      },
      {
        id: 9203,
        price: "100000.00",
        deal: "sale",
        sqm: "50.00",
        ppm2: 2000,
        property_type: "apartments",
        detailed: false,
      },
    ]);
    const history = await db.pool.query(
      "SELECT article_id::int AS id, price, source FROM lean.price_history ORDER BY article_id",
    );
    assert.deepEqual(history.rows, [
      { id: 9201, price: "120000.00", source: "api_price_history" },
      { id: 9203, price: "100000.00", source: "search" },
    ]);
    assert.equal(await db.hasRecentFinishedRun(45, SEARCH_A.searchKey), true);
    assert.equal(await db.hasRecentFinishedRun(45, SEARCH_B.searchKey), false);
  },
);
