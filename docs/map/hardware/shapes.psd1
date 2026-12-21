# The drawings of the hardware for the poster and for the view of ARCADE.
# One SVG file in this folder for each entry. The scripts put the content of the
# file into their own SVG (Get-HomelabShape in tools/homelab-map/HomelabMap.psm1).
#
# - Width, Height: the space that the drawing uses, in pixels.
# - Anchor: the places where a cable or a disk connects, as x, y from the top left
#   corner of the drawing. When you move a port in the SVG, change its anchor.
# - A host of the inventory selects its drawing with the key Picture.
#
# The drawings are original simple shapes. Do not put a picture of a vendor or of a
# manual here: the poster is public.
@{
    Shapes = @{
        'ont'          = @{ Width = 170;  Height = 106; Anchor = @{ Lan = 92, 97; Fibre = 138, 97 } }
        'router'       = @{ Width = 380;  Height = 162; Anchor = @{ Wan = 198, 127; Lan = 234, 127; Lan1 = 94, 127 } }
        'switch'       = @{ Width = 320;  Height = 62;  Anchor = @{ In = 160, 0; Port1 = 75, 51; Port2 = 123, 51; Port3 = 171, 51; Port4 = 219, 51; Port5 = 267, 51 } }
        'tower'        = @{ Width = 300;  Height = 310; Anchor = @{ Eth = 150, 0 } }
        'the-grid'          = @{ Width = 260;  Height = 116; Anchor = @{ Eth = 57, 24 } }
        'argon'        = @{ Width = 260;  Height = 112; Anchor = @{ Eth = 220, 55 } }
        'shield'       = @{ Width = 192;  Height = 66;  Anchor = @{ Eth = 163, 30 } }
        'ps4'          = @{ Width = 200;  Height = 80;  Anchor = @{ Eth = 177, 31 } }
        'disk-hdd'     = @{ Width = 100;  Height = 130; Anchor = @{ Data = 0, 65 } }
        'disk-ssd'     = @{ Width = 92;   Height = 122; Anchor = @{ Data = 0, 61 } }
        'disk-nvme'    = @{ Width = 300;  Height = 46;  Anchor = @{} }
        'disk-usb-hdd' = @{ Width = 128;  Height = 92;  Anchor = @{ Data = 128, 75 } }
        'disk-usb-ssd' = @{ Width = 128;  Height = 92;  Anchor = @{ Data = 108, 46 } }
        'x570-case'    = @{ Width = 1096; Height = 828; Anchor = @{
                Lan = 52, 321
                Usb1 = 52, 389; Usb2 = 52, 419; Usb3 = 52, 449
                Sata1 = 562, 564; Sata2 = 562, 594; Sata3 = 562, 624; Sata4 = 562, 654
                M2_1 = 118, 358; M2_2 = 118, 554; M2_3 = 118, 644
                Bay = 662, 56
            }
        }
    }
}
