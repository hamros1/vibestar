module wildstar.protocol.experience;

import wildstar.protocol.bits : BitWriter;
import wildstar.protocol.frame : encodeFrame;

@safe:

enum XpReason : uint { general = 0, kill = 2, quest = 3 }

ubyte[] experienceGained(uint amount, XpReason reason, uint target)
{
    BitWriter b;
    b.put!32(amount);
    b.put!32(0); // rested bonus
    b.put!32(0); // signature bonus
    b.put!32(reason);
    b.put!32(target);
    return encodeFrame(0x1ac, b.bytes);
}

ubyte[] levelChanged(uint unit, uint level)
{
    BitWriter b;
    b.put!32(unit);
    b.put!5(10); // level, integer stat
    b.put!32(level);
    return encodeFrame(0x938, b.bytes);
}
