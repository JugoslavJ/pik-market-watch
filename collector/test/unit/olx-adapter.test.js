"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {
  attributeCode,
  adaptSearchBody,
  adaptDetailBody,
} = require("../../src/olx-adapter");
const { mapSearchPage, mapListingDetail } = require("../../src/payload-mapper");

test("attribute names map to the legacy attr codes", () => {
  assert.equal(attributeCode("Broj soba"), "broj-soba");
  assert.equal(attributeCode("Garaža"), "garaza");
  assert.equal(attributeCode("Okućnica kvadratura"), "okucnica-kvadratura");
  assert.equal(attributeCode("Uknjiženo / ZK"), "uknjizeno-zk");
});

test("new search body maps through the existing page mapper", () => {
  const body = adaptSearchBody(
    {
      listings: [
        {
          id: 7,
          title: "Dvosoban stan 41m2",
          price: 160000,
          priceLabel: "160.000 KM",
          date: 1794394156,
          rent: false,
          shop: true,
          attributes: [
            { label: "Kvadrata", value: "41 ㎡" },
            { label: "Broj Soba", value: "dvosoban (2)" },
          ],
        },
      ],
      total: 1957,
      page: 2,
      lastPage: 40,
    },
    50,
  );
  const page = mapSearchPage(body);
  assert.deepEqual(page.meta, { total: 1957, lastPage: 40, currentPage: 2 });
  assert.equal(page.cards[0].sqm, 41);
  assert.equal(page.cards[0].rooms, "2");
  assert.equal(page.cards[0].sellerType, "shop");
  assert.equal(page.cards[0].dealType, "sale");
});

test("search results posted as sales in the daily-rent category stay daily", () => {
  const { cards } = mapSearchPage(
    adaptSearchBody({
      listings: [
        {
          id: 8,
          title: "Stan na dan",
          price: 80,
          categoryId: 2668,
          rent: false,
        },
      ],
      total: 1,
      page: 1,
      lastPage: 1,
    }),
  );
  assert.equal(cards[0].categoryId, 2668);
  assert.equal(cards[0].dealType, "daily_rent");
  assert.equal(cards[0].price, 80);
});

test("new article body maps through the existing detail mapper", () => {
  const body = adaptDetailBody({
    article: {
      id: 9,
      title: "Stan",
      status: "active",
      listingType: "sell",
      pricing: { final: 160000, label: "160.000 KM", show: true },
      priceHistory: [],
      category: { id: 23 },
      location: { lat: 44.76, lng: 17.23 },
      seller: { type: "private" },
      createdAt: 1793796197,
      updatedAt: 1794394156,
      attributes: [
        { name: "Broj soba", value: "Dvosoban (2)" },
        { name: "Garaža", value: "true" },
      ],
    },
  });
  const detail = mapListingDetail(body, 9);
  assert.equal(detail.categoryId, 23);
  assert.equal(detail.longitude, 17.23);
  assert.equal(detail.rooms, "2");
  assert.equal(detail.garage, true);
  assert.equal(detail.sellerType, "private");
});
