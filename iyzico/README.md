# iyzico — LOOK iyzipay paketi

İyzico ödeme sistemi entegrasyonu. IYZWSv2 imzalama, 3DS, iptal/iade, kart saklama.

> **Not tried against a real iyzico account.** Request signing, every endpoint path, the DELETE
> method for card removal, the callback and payment-response signature field order, and the
> trailing-zero price rule were each checked line-by-line against iyzico's own official PHP SDK
> source and its current signature-validation docs page, and tested against a local stand-in
> server. Still try the flow you use with sandbox keys before taking real payments — a live HTTP
> round-trip has not been done.

> **Earlier copies of this package could not work with iyzico** (request signature, 3-D Secure
> completion, instalment and card deletion requests). If you installed it before, update.
> `iyzico_3ds_complete` now takes the payment id and conversation data.

> **Webhooks are not supported.** The package has no function to verify the signature of an iyzico
> webhook; `iyzico_verify_callback` covers the 3-D Secure callback only.

## Kurulum

```bash
lk install github.com/codlook/look-packages/iyzico
```

## Hızlı Başlangıç

```lk
use "pkg/iyzico/iyzico.lk";

$iyzico = iyzico_config("api-key", "secret-key", true); // true = sandbox

$result = iyzico_pay($iyzico, [
    "conversationId" => "siparis-123",
    "price"          => "100.0",
    "paidPrice"      => "100.0",
    "paymentCard"    => [
        "cardHolderName" => "Ad Soyad",
        "cardNumber"     => "5528790000000008",
        "expireMonth"    => "12",
        "expireYear"     => "2030",
        "cvc"            => "123",
        "registerCard"   => 0
    ],
    "buyer" => [
        "id"                  => "BY789",
        "name"                => "Ad",
        "surname"             => "Soyad",
        "gsmNumber"           => "+905350000000",
        "email"               => "musteri@example.com",
        "identityNumber"      => "74300864791",
        "registrationAddress" => "Adres",
        "ip"                  => "85.34.78.112",
        "city"                => "Istanbul",
        "country"             => "Turkey"
    ],
    "shippingAddress" => [
        "contactName" => "Ad Soyad",
        "city"        => "Istanbul",
        "country"     => "Turkey",
        "address"     => "Adres"
    ],
    "billingAddress" => [
        "contactName" => "Ad Soyad",
        "city"        => "Istanbul",
        "country"     => "Turkey",
        "address"     => "Adres"
    ],
    "basketItems" => [
        ["id" => "BI101", "name" => "Ürün", "category1" => "Elektronik",
         "itemType" => "PHYSICAL", "price" => "100.0"]
    ]
]);

if (iyzico_success($result)) {
    print("Ödeme başarılı! paymentId: " . $result["paymentId"]);
} else {
    print("Hata: " . iyzico_error($result));
}
```

## 3-D Secure callback

**If your application uses `session::` or `cookie::`**, add `csrf::exempt("/iyzico/callback")`: iyzico's
POST carries no CSRF token and would get `403`. Add it only then, because any use of `csrf::` turns
the protection on for the whole application. An exempted route cannot use the session or cookies.
Exempt only a route that verifies the provider's signature before it does anything: on a route
that does not, the exemption simply removes the protection.

```lk
route("POST", "/iyzico/callback", function() use ($iyzico) {
    $post = [
        "conversationData" => request::post("conversationData"),
        "conversationId"   => request::post("conversationId"),
        "mdStatus"         => request::post("mdStatus"),
        "paymentId"        => request::post("paymentId"),
        "status"           => request::post("status"),
        "signature"        => request::post("signature")
    ]
    if (!iyzico_verify_callback($iyzico, $post)) { return response::error(400, "bad signature") }
    if ($post["status"] != "success" || $post["mdStatus"] != "1") { return response::error(402, "3-D Secure failed") }

    $result = iyzico_3ds_complete($iyzico, $post["conversationId"], $post["paymentId"], $post["conversationData"])
    if (!iyzico_success($result) || !iyzico_verify_payment($iyzico, $result)) { return response::error(402, "payment failed") }
    # Compare $result["price"] and $result["basketId"] with your order, and handle each order once.
})
```

## Fonksiyonlar

### Yapılandırma
| Fonksiyon | Açıklama |
|-----------|----------|
| `iyzico_config($api_key, $secret_key, $sandbox)` | Config objesi oluşturur |

### Ödeme
| Fonksiyon | Açıklama |
|-----------|----------|
| `iyzico_pay($config, $request)` | Direkt ödeme (3DS'siz) |
| `iyzico_pay_retrieve($config, $payment_id, $conv_id)` | Ödeme sorgula |
| `iyzico_3ds_init($config, $request)` | 3DS başlat — `threeDSHtmlContent` döner (base64; `crypto::base64_decode` ile çöz) |
| `iyzico_3ds_complete($config, $conv_id, $payment_id, $conversation_data)` | 3DS callback sonrası tamamla |
| `iyzico_verify_callback($config, $post)` → bool | Is the callback POST signed by iyzico? |
| `iyzico_verify_payment($config, $result)` → bool | Is the payment answer signed by iyzico? |

### İptal / İade
| Fonksiyon | Açıklama |
|-----------|----------|
| `iyzico_cancel($config, $payment_id, $conv_id, $reason)` | Ödeme iptal |
| `iyzico_refund($config, $transaction_id, $price, $conv_id)` | Kısmi/tam iade |

### Kart Saklama
| Fonksiyon | Açıklama |
|-----------|----------|
| `iyzico_card_save($config, $external_id, $email, $card)` | Kart kaydet |
| `iyzico_card_list($config, $card_user_key)` | Kayıtlı kartlar |
| `iyzico_card_delete($config, $card_user_key, $card_token)` | Kart sil |

### Diğer
| Fonksiyon | Açıklama |
|-----------|----------|
| `iyzico_installments($config, $bin, $price)` | Taksit seçenekleri |
| `iyzico_success($result)` → bool | Başarı kontrolü |
| `iyzico_error($result)` → string\|null | Hata mesajı |
