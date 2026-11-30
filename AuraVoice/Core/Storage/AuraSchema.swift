//
//  AuraSchema.swift
//  AuraVoice
//
//  SwiftData şemasının sürüm katmanı.
//
//  Neden şimdi: uygulama henüz yayınlanmadı, yani kullanıcı cihazında
//  sürümsüz bir store yok. Sürümleme ilk yayından ÖNCE eklenirse her
//  kullanıcı store'u "V1" olarak doğar ve ileride bir model değişikliği,
//  eski store'un hangi sürüm olduğunu bilen bir göç planıyla açılır. Sonradan
//  eklenseydi, hafif göçün çözemediği ilk değişiklikte `ModelContainer`
//  açılamaz, kod bellek içi moda düşer ve kullanıcı notlarını göremezdi.
//
//  Bu dosya model tiplerinin ADINI ya da ALANLARINI değiştirmiyor; yalnızca
//  bugünkü `NoteEntity` ve `TranscriptSegmentEntity`yi "V1" diye etiketliyor.
//  Store'daki varlık özetleri (hash) aynı kaldığı için sürümsüz açılmış bir
//  geliştirme store'u da bu plan altında V1 olarak tanınıyor (bkz.
//  `SemaSurumTests`).
//

import Foundation
import SwiftData

// MARK: - V1

/// İlk yayın şeması: bugünkü iki model, olduğu gibi.
///
/// ÖNEMLİ — V2 eklenirken: V1 bugün üst düzey model tiplerini gösteriyor,
/// çünkü henüz tek sürüm var. Bir modelin alanı değişeceği gün, V1'in
/// gösterdiği tipler O GÜNKÜ hâliyle dondurulmalı (sınıfların o anki kopyası
/// bu enum'un içine taşınır), değişiklik `AuraSchemaV2`'de yapılır ve plana
/// bir `MigrationStage` eklenir. Aksi halde V1 ile V2 aynı tipleri gösterir,
/// iki sürümün özeti aynı çıkar ve SwiftData eski store'u tanıyamaz.
public enum AuraSchemaV1: VersionedSchema {

    // Hesaplanan özellikler: saklı `static` değerler Swift 6'nın katı
    // eşzamanlılık denetiminde "Sendable değil" uyarısı/hatası doğurabiliyor.
    public static var versionIdentifier: Schema.Version {
        Schema.Version(1, 0, 0)
    }

    public static var models: [any PersistentModel.Type] {
        [
            NoteEntity.self,
            TranscriptSegmentEntity.self
        ]
    }
}

// MARK: - Göç planı

/// Şema sürümlerinin sırası ve aralarındaki göç aşamaları.
///
/// Bugün tek sürüm var, aşama yok: plan yalnızca store'u "V1" olarak
/// etiketliyor. Yeni sürüm eklenince `schemas` listesinin SONUNA eklenir
/// (liste eskiden yeniye sıralı olmalı) ve iki sürüm arası için
/// `.lightweight(fromVersion:toVersion:)` ya da gerekiyorsa `.custom` bir
/// aşama yazılır.
public enum AuraMigrationPlan: SchemaMigrationPlan {

    public static var schemas: [any VersionedSchema.Type] {
        [AuraSchemaV1.self]
    }

    public static var stages: [MigrationStage] {
        []
    }
}
