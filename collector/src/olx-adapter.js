"use strict";

// OLX replaced its snake_case API (/api/search, /api/listings/<id>) with a
// camelCase one (/api/search/results, /api/articles/<id>). These adapters turn
// the new payloads into the legacy shape that payload-mapper.js, the archive
// and replay already understand, so only this file knows about the new format.

const TRANSLITERATION = { č: "c", ć: "c", š: "s", ž: "z", đ: "dj" };

/** "Garaža" -> "garaza", "Broj soba" -> "broj-soba" (the old attr_code). */
function attributeCode(name) {
  return String(name ?? "")
    .toLowerCase()
    .replace(/[čćšžđ]/g, (c) => TRANSLITERATION[c])
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
}

/** "41 ㎡" -> 41; text such as "dvosoban (2)" is kept as is. */
function numericPrefix(value) {
  if (typeof value !== "string") return value;
  const match = value.trim().match(/^(\d+(?:[.,]\d+)?)\s*\S*$/);
  return match ? Number(match[1].replace(",", ".")) : value;
}

function isNewSearchBody(body) {
  return Boolean(body) && Array.isArray(body.listings);
}

function adaptSearchItem(item) {
  if (!item || typeof item !== "object") return item;
  return {
    id: item.id,
    type: item.type,
    title: item.title,
    price: item.price,
    display_price: item.priceLabel,
    date: item.date,
    state: item.state,
    category_id: item.categoryId,
    top_category_id: item.topCategoryId,
    listing_type: item.rent === true ? "rent" : "sell",
    user_type: item.shop === true ? "shop" : "private",
    special_labels: Array.isArray(item.attributes)
      ? item.attributes.map((a) => ({
          label: a?.label,
          value: numericPrefix(a?.value),
        }))
      : [],
  };
}

function adaptSearchBody(body, perPage = null) {
  return {
    data: body.listings.map(adaptSearchItem),
    meta: {
      total: body.total,
      last_page: body.lastPage,
      current_page: body.page,
      per_page: perPage,
    },
  };
}

function isNewDetailBody(body) {
  return (
    Boolean(body) &&
    typeof body === "object" &&
    Boolean(body.article) &&
    typeof body.article === "object"
  );
}

function adaptDetailBody(body) {
  const a = body.article;
  const pricing = a.pricing || {};
  const loc = a.location;
  return {
    id: a.id,
    type: a.type,
    views: a.views,
    title: a.title,
    slug: a.slug,
    status: a.status,
    visible: a.visible,
    available: a.available,
    state: a.state,
    listing_type: a.listingType,
    show_price: pricing.show,
    price_by_agreement: pricing.agreement,
    price: pricing.final ?? pricing.listing ?? pricing.base,
    display_price: pricing.label,
    regular_price: pricing.old,
    has_discount: pricing.hasListingDiscount,
    price_history: a.priceHistory,
    category_id: a.category?.id,
    location:
      loc && typeof loc === "object" ? { lat: loc.lat, lon: loc.lng } : null,
    user: a.seller ? { type: a.seller.type } : null,
    created_at: a.createdAt,
    date: a.updatedAt,
    attributes: (Array.isArray(a.attributes) ? a.attributes : []).map(
      (attr) => ({
        attr_code: attributeCode(attr?.name),
        name: attr?.name,
        value: attr?.value,
      }),
    ),
  };
}

module.exports = {
  attributeCode,
  isNewSearchBody,
  adaptSearchBody,
  isNewDetailBody,
  adaptDetailBody,
};
