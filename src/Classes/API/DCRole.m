#import "DCRole.h"
#import "DCCacheManager.h"

@interface DCRole ( )
@property (nonatomic, strong) id metadataRevisionToken;
@end

@implementation DCRole

- (id)metadataRevision {
    @synchronized (self) {
        if (!self.metadataRevisionToken) self.metadataRevisionToken = [NSObject new];
        return self.metadataRevisionToken;
    }
}
- (void)restoreMetadataRevision:(id)revision { @synchronized (self) { self.metadataRevisionToken = revision; } }
@synthesize snowflake = _snowflake;
- (void)setSnowflake:(DCSnowflake *)value {
    @synchronized (self) {
        if (_snowflake == value || [_snowflake isEqual:value]) return;
        _snowflake = [value copy];
        self.metadataRevisionToken = nil;
    }
}
@synthesize name = _name;
- (void)setName:(NSString *)value {
    @synchronized (self) {
        if (_name == value || [_name isEqual:value]) return;
        _name = [value copy];
        self.metadataRevisionToken = nil;
    }
}
@synthesize iconID = _iconID;
- (void)setIconID:(DCSnowflake *)value {
    @synchronized (self) {
        if (_iconID == value || [_iconID isEqual:value]) return;
        _iconID = [value copy];
        self.metadataRevisionToken = nil;
    }
}
@synthesize unicodeEmoji = _unicodeEmoji;
- (void)setUnicodeEmoji:(NSString *)value {
    @synchronized (self) {
        if (_unicodeEmoji == value || [_unicodeEmoji isEqual:value]) return;
        _unicodeEmoji = [value copy];
        self.metadataRevisionToken = nil;
    }
}
@synthesize permissions = _permissions;
- (void)setPermissions:(NSString *)value {
    @synchronized (self) {
        if (_permissions == value || [_permissions isEqual:value]) return;
        _permissions = [value copy];
        self.metadataRevisionToken = nil;
    }
}
@synthesize color = _color;
- (void)setColor:(NSInteger)value {
    @synchronized (self) {
        if (_color == value) return;
        _color = value;
        self.metadataRevisionToken = nil;
    }
}
@synthesize position = _position;
- (void)setPosition:(NSInteger)value {
    @synchronized (self) {
        if (_position == value) return;
        _position = value;
        self.metadataRevisionToken = nil;
    }
}
@synthesize flags = _flags;
- (void)setFlags:(NSInteger)value {
    @synchronized (self) {
        if (_flags == value) return;
        _flags = value;
        self.metadataRevisionToken = nil;
    }
}
@synthesize hoist = _hoist;
- (void)setHoist:(BOOL)value {
    @synchronized (self) {
        if (_hoist == value) return;
        _hoist = value;
        self.metadataRevisionToken = nil;
    }
}
@synthesize managed = _managed;
- (void)setManaged:(BOOL)value {
    @synchronized (self) {
        if (_managed == value) return;
        _managed = value;
        self.metadataRevisionToken = nil;
    }
}
@synthesize mentionable = _mentionable;
- (void)setMentionable:(BOOL)value {
    @synchronized (self) {
        if (_mentionable == value) return;
        _mentionable = value;
        self.metadataRevisionToken = nil;
    }
}

- (NSString *)description {
    return [NSString
        stringWithFormat:@"[Role] Snowflake: %@, Name: %@, Color: %ld, Hoist: %d, Unicode Emoji: %@, Position: %ld, Permissions: %@, Managed: %d, Mentionable: %d, Flags: %ld",
                         self.snowflake,
                         self.name,
                         (long)self.color,
                         self.hoist,
                         self.unicodeEmoji,
                         (long)self.position,
                         self.permissions,
                         self.managed,
                         self.mentionable,
                         (long)self.flags];
}

#pragma mark - NSCoding

- (void)encodeWithCoder:(NSCoder *)aCoder {
    [aCoder encodeObject:self.snowflake forKey:@"snowflake"];
    [aCoder encodeObject:self.name forKey:@"name"];
    [aCoder encodeInteger:self.color forKey:@"color"];
    [aCoder encodeBool:self.hoist forKey:@"hoist"];
    [aCoder encodeObject:self.iconID forKey:@"iconID"];
    [aCoder encodeObject:self.unicodeEmoji forKey:@"unicodeEmoji"];
    [aCoder encodeInteger:self.position forKey:@"position"];
    [aCoder encodeObject:self.permissions forKey:@"permissions"];
    [aCoder encodeBool:self.managed forKey:@"managed"];
    [aCoder encodeBool:self.mentionable forKey:@"mentionable"];
    [aCoder encodeInteger:self.flags forKey:@"flags"];
    // UIImage icon is runtime state and is deliberately not archived.
}

- (id)initWithCoder:(NSCoder *)aDecoder {
    CFAbsoluteTime decodeStart = DCCacheGuildProfileBegin();
    self = [super init];
    if (self) {
        self.snowflake = [aDecoder decodeObjectForKey:@"snowflake"];
        self.name = [aDecoder decodeObjectForKey:@"name"];
        self.color = [aDecoder decodeIntegerForKey:@"color"];
        self.hoist = [aDecoder decodeBoolForKey:@"hoist"];
        self.iconID = [aDecoder decodeObjectForKey:@"iconID"];
        self.unicodeEmoji = [aDecoder decodeObjectForKey:@"unicodeEmoji"];
        self.position = [aDecoder decodeIntegerForKey:@"position"];
        self.permissions = [aDecoder decodeObjectForKey:@"permissions"];
        self.managed = [aDecoder decodeBoolForKey:@"managed"];
        self.mentionable = [aDecoder decodeBoolForKey:@"mentionable"];
        self.flags = [aDecoder decodeIntegerForKey:@"flags"];
    }
    DCCacheGuildProfileEnd(DCCacheGuildObjectTypeRole, decodeStart);
    return self;
}
@end
