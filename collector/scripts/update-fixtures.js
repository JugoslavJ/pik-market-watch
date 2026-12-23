"use strict";

const fs = require("fs");
const path = require("path");

const { fetchSearchPage, fetchListing, toApiSearchUrl } = require("../src/api");

// Banja Luka apartment search used by the recorded mapping fixture.
const SEARCH_URL = "https://olx.ba/pretraga?category_id=23&canton=11&cities=79";
const LISTING_ID = 69441462; // stable older Banja Luka ad with rich attributes

// Fixtures hold the adapted payloads that payload-mapper.js reads. Pass another
// directory to inspect fresh payloads without replacing the recorded ones.
const dir = path.resolve(
  process.argv[2] || path.join(__dirname, "..", "test", "fixtures"),
);

(async () => {
  fs.mkdirSync(dir, { recursive: true });
  const save = (name, body) =>
    fs.writeFileSync(path.join(dir, name), JSON.stringify(body, null, 2));

  const { sourcePayload: search } = await fetchSearchPage(
    toApiSearchUrl(SEARCH_URL, 40),
    20000,
  );
  const listing = await fetchListing(LISTING_ID, 20000);
  save("api-search-page1.json", search);
  save("api-listing-detail.json", listing);

  console.log(
    `search fixture : ${search.data.length} items · ` +
      `total=${search.meta.total} · last_page=${search.meta.last_page}`,
  );
  console.log(
    `listing fixture: id=${listing.id} · views=${listing.views} · ` +
      `attributes=${listing.attributes.length} · price_history=` +
      `${Array.isArray(listing.price_history) ? listing.price_history.length : "-"}`,
  );
  console.log("fixtures written to", dir);
})().catch((err) => {
  console.error("[update-fixtures] failed:", err.message);
  process.exit(1);
});
