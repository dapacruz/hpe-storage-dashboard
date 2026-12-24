# An executive summary (Get-ExecutiveSummary) as a Word document, built as OpenXML parts in a zip: no Word or
# extra modules needed on the server. Charts are native Word charts with their numbers inside the chart, so they
# print sharply and need no image library.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# Colors, from the layout the summary copies.
$DocxColor = @{
    Text = '1F2933'; Muted = '5F6B76'; Accent = '01876A'; TileFill = 'F3F6F8'; Rule = 'D5DBE1'
    Head = '1F2933'; SubHead = '37434F'; Gray = '808080'; Blue = '2F6DB5'
}
# Heat shades for a share in the protection table: light to dark blue (white text on the darkest).
$DocxHeat = @(@(2, 'F4F8FC'), @(25, 'DCE8F6'), @(50, 'B5CEEC'), @(75, '7DA6DA'), @(101, '2F6DB5'))
# The same for unprotected shares, light to dark orange.
$DocxHeatWarm = @(@(2, 'FEF6F1'), @(25, 'FCE3D3'), @(50, 'F8C3A3'), @(75, 'EF9466'), @(101, 'C8582A'))
# Series colors for applications in the charts.
$DocxSeriesColors = @('2E7DD7', 'F05A7E', '8CBD22', '808080', '3F3F46', '2A9090', '6E6B21', 'C4C243', 'E0884B', '7A5195', '4FB0C6', 'B5651D')

function ConvertTo-DocxText {
    param([AllowNull()] [AllowEmptyString()] [string]$Text)
    if ($null -eq $Text) { return '' }
    [System.Security.SecurityElement]::Escape(($Text -replace '[\x00-\x08\x0b\x0c\x0e-\x1f]', ''))
}

# One run of text. -Size is in points.
function New-DocxRun {
    param([AllowEmptyString()] [string]$Text, [switch]$Bold, [string]$Color, [double]$Size, [switch]$NoProof)
    $props = ''
    if ($Bold) { $props += '<w:b/>' }
    if ($NoProof) { $props += '<w:noProof/>' }    # no spelling squiggles (names, units in tables)
    if ($Color) { $props += "<w:color w:val=""$Color""/>" }
    if ($Size) { $props += '<w:sz w:val="{0}"/>' -f [math]::Round($Size * 2) }
    if ($props) { $props = "<w:rPr>$props</w:rPr>" }
    '<w:r>{0}<w:t xml:space="preserve">{1}</w:t></w:r>' -f $props, (ConvertTo-DocxText $Text)
}

# One paragraph of runs. Spacing is in points.
function New-DocxParagraph {
    param([string[]]$Runs, [string]$Style, [string]$Align, $Before, $After, [switch]$KeepNext, [switch]$Tight, [double]$LineExact, [int]$Hanging)
    $props = ''
    if ($Style) { $props += "<w:pStyle w:val=""$Style""/>" }
    if ($KeepNext) { $props += '<w:keepNext/>' }
    $spacing = ''
    if ($null -ne $Before) { $spacing += ' w:before="{0}"' -f [math]::Round($Before * 20) }
    if ($null -ne $After) { $spacing += ' w:after="{0}"' -f [math]::Round($After * 20) }
    if ($LineExact) { $spacing += ' w:line="{0}" w:lineRule="exact"' -f [math]::Round($LineExact * 20) }    # points
    elseif ($Tight) { $spacing += ' w:line="240" w:lineRule="auto"' }
    if ($spacing) { $props += "<w:spacing$spacing/>" }
    # -Hanging: twips the lines after the first are indented by (the first starts at the margin; a tab reaches the indent).
    if ($Hanging) { $props += '<w:ind w:left="{0}" w:hanging="{0}"/>' -f $Hanging }
    if ($Align) { $props += "<w:jc w:val=""$Align""/>" }
    if ($props) { $props = "<w:pPr>$props</w:pPr>" }
    '<w:p>{0}{1}</w:p>' -f $props, ($Runs -join '')
}

# A table cell: width in twentieths of a point (dxa), optional fill, and its paragraphs.
function New-DocxCell {
    param([int]$Width, [string]$Fill, [string[]]$Paragraphs, [int]$Span = 1, [string]$LeftBorder, [string]$TopBorder, [string]$BottomBorder,
        [ValidateSet('', 'restart', 'continue')] [string]$VMerge = '', [ValidateSet('top', 'center', 'bottom')] [string]$VAlign = 'center')
    $props = '<w:tcW w:w="{0}" w:type="dxa"/>' -f $Width
    if ($Span -gt 1) { $props += "<w:gridSpan w:val=""$Span""/>" }
    if ($VMerge) { $props += "<w:vMerge w:val=""$VMerge""/>" }
    # Borders on the cell's edges: "color" or "color:size" in eighths of a point, or "nil" for none.
    $edge = {
        param($Side, $Spec)
        if (-not $Spec) { return '' }
        if ($Spec -eq 'nil') { return "<w:$Side w:val=""nil""/>" }
        $color, $size = $Spec -split ':'
        if (-not $size) { $size = 18 }
        "<w:$Side w:val=""single"" w:sz=""$size"" w:space=""0"" w:color=""$color""/>"
    }
    $edges = (& $edge 'top' $TopBorder) + (& $edge 'left' $LeftBorder) + (& $edge 'bottom' $BottomBorder)
    if ($edges) { $props += "<w:tcBorders>$edges</w:tcBorders>" }
    if ($Fill) { $props += "<w:shd w:val=""clear"" w:color=""auto"" w:fill=""$Fill""/>" }
    $props += "<w:vAlign w:val=""$VAlign""/>"
    '<w:tc><w:tcPr>{0}</w:tcPr>{1}</w:tc>' -f $props, ($Paragraphs -join '')
}

# A table: column widths (dxa), rows (each the joined cells, or @{ Cells; Height } for a row of an exact height in
# dxa), and its border style: Tiles (white gaps between shaded tiles), Rules (horizontal rules between rows) or
# Spaced (no table borders; real gaps between cells, so no rule ever touches a shaded cell: Word draws such rules
# slightly off at some zoom levels, leaving a stripe of the shade beside them). -HeaderRows repeat on each page.
function New-DocxTable {
    param([int[]]$Widths, [object[]]$Rows, [ValidateSet('Tiles', 'Rules', 'Spaced')] [string]$Borders = 'Rules', [int]$HeaderRows = 0)
    $total = ($Widths | Measure-Object -Sum).Sum
    $rule  = $script:DocxColor.Rule
    $border = if ($Borders -eq 'Tiles') {
        '<w:top w:val="nil"/><w:left w:val="nil"/><w:bottom w:val="nil"/><w:right w:val="nil"/><w:insideH w:val="nil"/><w:insideV w:val="single" w:sz="36" w:space="0" w:color="FFFFFF"/>'
    }
    elseif ($Borders -eq 'Spaced') {
        '<w:top w:val="nil"/><w:left w:val="nil"/><w:bottom w:val="nil"/><w:right w:val="nil"/><w:insideH w:val="nil"/><w:insideV w:val="nil"/>'
    }
    else {
        "<w:top w:val=""single"" w:sz=""4"" w:space=""0"" w:color=""$rule""/><w:left w:val=""nil""/><w:bottom w:val=""single"" w:sz=""4"" w:space=""0"" w:color=""$rule""/><w:right w:val=""nil""/><w:insideH w:val=""single"" w:sz=""4"" w:space=""0"" w:color=""$rule""/><w:insideV w:val=""nil""/>"
    }
    $margins = if ($Borders -eq 'Tiles') { '<w:top w:w="40" w:type="dxa"/><w:left w:w="140" w:type="dxa"/><w:bottom w:w="40" w:type="dxa"/><w:right w:w="100" w:type="dxa"/>' }
               elseif ($Borders -eq 'Spaced') { '<w:top w:w="0" w:type="dxa"/><w:left w:w="70" w:type="dxa"/><w:bottom w:w="0" w:type="dxa"/><w:right w:w="70" w:type="dxa"/>' }
               else { '<w:top w:w="60" w:type="dxa"/><w:left w:w="100" w:type="dxa"/><w:bottom w:w="60" w:type="dxa"/><w:right w:w="100" w:type="dxa"/>' }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("<w:tbl><w:tblPr><w:tblW w:w=""$total"" w:type=""dxa""/>$(if ($Borders -eq 'Spaced') { '<w:tblCellSpacing w:w="15" w:type="dxa"/>' })<w:tblBorders>$border</w:tblBorders><w:tblLayout w:type=""fixed""/><w:tblCellMar>$margins</w:tblCellMar>")
    [void]$sb.Append('<w:tblLook w:val="04A0" w:firstRow="1" w:lastRow="0" w:firstColumn="1" w:lastColumn="0" w:noHBand="0" w:noVBand="1"/></w:tblPr><w:tblGrid>')
    foreach ($w in $Widths) { [void]$sb.Append("<w:gridCol w:w=""$w""/>") }
    [void]$sb.Append('</w:tblGrid>')
    for ($i = 0; $i -lt $Rows.Count; $i++) {
        $row = $Rows[$i]; $height = ''
        if ($row -is [System.Collections.IDictionary]) { $height = "<w:trHeight w:val=""$($row.Height)"" w:hRule=""exact""/>"; $row = $row.Cells }
        $rowProps = if ($i -lt $HeaderRows) { "<w:trPr><w:cantSplit/>$height<w:tblHeader/></w:trPr>" } else { "<w:trPr><w:cantSplit/>$height</w:trPr>" }
        [void]$sb.Append("<w:tr>$rowProps$row</w:tr>")
    }
    [void]$sb.Append('</w:tbl>')
    $sb.ToString()
}

# A link to a bookmark in the same document (New-DocxBookmark), underlined.
function New-DocxLink {
    param([string]$Text, [string]$Anchor, [switch]$Bold, [double]$Size, [string]$Color)
    if (-not $Color) { $Color = $script:DocxColor.Blue }
    $props = ''
    if ($Bold) { $props += '<w:b/>' }
    $props += "<w:color w:val=""$Color""/>"
    if ($Size) { $props += '<w:sz w:val="{0}"/>' -f [math]::Round($Size * 2) }
    $props += '<w:u w:val="single"/>'
    '<w:hyperlink w:anchor="{0}" w:history="1"><w:r><w:rPr>{1}</w:rPr><w:t xml:space="preserve">{2}</w:t></w:r></w:hyperlink>' -f $Anchor, $props, (ConvertTo-DocxText $Text)
}

# A bookmark (a link target) at this point of a paragraph. Ids are unique within the document.
function New-DocxBookmark {
    param([string]$Name, [int]$Id)
    '<w:bookmarkStart w:id="{0}" w:name="{1}"/><w:bookmarkEnd w:id="{0}"/>' -f $Id, $Name
}

# A finding or note as a bullet: bold lead, then the rest.
function New-DocxBullet {
    param($Item)
    $runs = @()
    if ($Item.lead) { $runs += New-DocxRun -Text ($Item.lead + $(if ($Item.text) { ' ' } else { '' })) -Bold }
    if ($Item.text) { $runs += New-DocxRun -Text $Item.text }
    New-DocxParagraph -Runs $runs -Style 'ListBullet'
}

# ----- Charts ---------------------------------------------------------------------------------------------------

function New-DocxChartText {
    param([double]$Size = 9, [switch]$Bold, [string]$Color)
    if (-not $Color) { $Color = $script:DocxColor.Muted }
    '<c:txPr><a:bodyPr/><a:lstStyle/><a:p><a:pPr><a:defRPr sz="{0}"{1}><a:solidFill><a:srgbClr val="{2}"/></a:solidFill><a:latin typeface="Arial"/></a:defRPr></a:pPr><a:endParaRPr lang="en-US"/></a:p></c:txPr>' -f
        [math]::Round($Size * 100), $(if ($Bold) { ' b="1"' } else { ' b="0"' }), $Color
}

function New-DocxChartTitle {
    param([string]$Title, [string]$Subtitle)
    $sub = if ($Subtitle) {
        '<a:p><a:pPr><a:defRPr sz="900" b="0"/></a:pPr><a:r><a:rPr lang="en-US" sz="900" b="0"><a:solidFill><a:srgbClr val="{0}"/></a:solidFill><a:latin typeface="Arial"/></a:rPr><a:t>{1}</a:t></a:r></a:p>' -f $script:DocxColor.Muted, (ConvertTo-DocxText $Subtitle)
    }
    else { '' }
    '<c:title><c:tx><c:rich><a:bodyPr/><a:lstStyle/><a:p><a:pPr><a:defRPr sz="1200" b="1"/></a:pPr><a:r><a:rPr lang="en-US" sz="1200" b="1"><a:solidFill><a:srgbClr val="{0}"/></a:solidFill><a:latin typeface="Arial"/></a:rPr><a:t>{1}</a:t></a:r></a:p>{2}</c:rich></c:tx><c:overlay val="0"/></c:title><c:autoTitleDeleted val="0"/>' -f
        $script:DocxColor.Text, (ConvertTo-DocxText $Title), $sub
}

function New-DocxChartData {
    param([string[]]$Categories, [double[]]$Values, [string]$Format = 'General')
    $cat = [System.Text.StringBuilder]::new()
    [void]$cat.Append("<c:cat><c:strLit><c:ptCount val=""$($Categories.Count)""/>")
    for ($i = 0; $i -lt $Categories.Count; $i++) { [void]$cat.Append("<c:pt idx=""$i""><c:v>$(ConvertTo-DocxText $Categories[$i])</c:v></c:pt>") }
    [void]$cat.Append('</c:strLit></c:cat>')
    [void]$cat.Append("<c:val><c:numLit><c:formatCode>$(ConvertTo-DocxText $Format)</c:formatCode><c:ptCount val=""$($Values.Count)""/>")
    for ($i = 0; $i -lt $Values.Count; $i++) { [void]$cat.Append("<c:pt idx=""$i""><c:v>$($Values[$i].ToString('R', $script:invariant))</c:v></c:pt>") }
    [void]$cat.Append('</c:numLit></c:val>')
    $cat.ToString()
}

function New-DocxFill {
    param([string]$Color)
    if ($Color) { "<c:spPr><a:solidFill><a:srgbClr val=""$Color""/></a:solidFill></c:spPr>" } else { '<c:spPr><a:noFill/><a:ln><a:noFill/></a:ln></c:spPr>' }
}

# A chart's whole space. Its background is solid white, not transparent, so its dark text stays readable when Word
# shows the page dark (dark mode).
function New-DocxChartSpace {
    param([string]$Title, [string]$Subtitle, [string]$Plot, [switch]$Legend)
    $legendXml = if ($Legend) { '<c:legend><c:legendPos val="b"/><c:overlay val="0"/>{0}</c:legend>' -f (New-DocxChartText -Size 8 -Bold -Color $script:DocxColor.Text) } else { '' }
    ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
     '<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">' +
     '<c:roundedCorners val="0"/><c:chart>{0}<c:plotArea><c:layout/>{1}</c:plotArea>{2}<c:plotVisOnly val="1"/><c:dispBlanksAs val="gap"/></c:chart>' +
     '<c:spPr><a:solidFill><a:srgbClr val="FFFFFF"/></a:solidFill><a:ln><a:noFill/></a:ln></c:spPr>{3}</c:chartSpace>') -f
        (New-DocxChartTitle -Title $Title -Subtitle $Subtitle), $Plot, $legendXml, (New-DocxChartText)
}

function New-DocxAxes {
    param([string]$ValueTitle, [string]$Format = 'General', $Max)
    $grid = '<c:majorGridlines><c:spPr><a:ln w="6350"><a:solidFill><a:srgbClr val="E1E6EB"/></a:solidFill></a:ln></c:spPr></c:majorGridlines>'
    $axisLine = '<c:spPr><a:ln w="9525"><a:solidFill><a:srgbClr val="B8C2CC"/></a:solidFill></a:ln></c:spPr>'
    $title = if ($ValueTitle) {
        '<c:title><c:tx><c:rich><a:bodyPr rot="-5400000" vert="horz"/><a:lstStyle/><a:p><a:pPr><a:defRPr sz="800" b="0"/></a:pPr><a:r><a:rPr lang="en-US" sz="800" b="0"><a:solidFill><a:srgbClr val="{0}"/></a:solidFill><a:latin typeface="Arial"/></a:rPr><a:t>{1}</a:t></a:r></a:p></c:rich></c:tx><c:overlay val="0"/></c:title>' -f $script:DocxColor.Muted, (ConvertTo-DocxText $ValueTitle)
    }
    else { '' }
    $maxXml = if ($null -ne $Max) { '<c:max val="{0}"/><c:min val="0"/>' -f $Max } else { '<c:min val="0"/>' }
    ('<c:catAx><c:axId val="5001"/><c:scaling><c:orientation val="minMax"/></c:scaling><c:delete val="0"/><c:axPos val="b"/><c:numFmt formatCode="General" sourceLinked="0"/>' +
     '<c:majorTickMark val="none"/><c:minorTickMark val="none"/><c:tickLblPos val="nextTo"/>{0}{1}<c:crossAx val="5002"/><c:crosses val="autoZero"/><c:auto val="1"/><c:lblAlgn val="ctr"/><c:lblOffset val="100"/><c:noMultiLvlLbl val="0"/></c:catAx>' +
     '<c:valAx><c:axId val="5002"/><c:scaling><c:orientation val="minMax"/>{2}</c:scaling><c:delete val="0"/><c:axPos val="l"/>{3}{4}<c:numFmt formatCode="{5}" sourceLinked="0"/>' +
     '<c:majorTickMark val="none"/><c:minorTickMark val="none"/><c:tickLblPos val="nextTo"/><c:spPr><a:ln><a:noFill/></a:ln></c:spPr>{6}<c:crossAx val="5001"/><c:crosses val="autoZero"/><c:crossBetween val="between"/>{7}</c:valAx>') -f
        $axisLine, (New-DocxChartText -Size 8), $maxXml, $grid, $title, (ConvertTo-DocxText $Format), (New-DocxChartText -Size 8),
        $(if ($null -ne $Max) { '<c:majorUnit val="{0}"/>' -f ($Max / 4) } else { '' })
}

# Grouped columns: one group per category, one series per application (percent of the application's data).
function New-DocxGroupedChart {
    param([string]$Title, [string]$Subtitle, [string[]]$Categories, [object[]]$Series)
    $plot = [System.Text.StringBuilder]::new()
    [void]$plot.Append('<c:barChart><c:barDir val="col"/><c:grouping val="clustered"/><c:varyColors val="0"/>')
    for ($i = 0; $i -lt $Series.Count; $i++) {
        $s = $Series[$i]
        [void]$plot.Append("<c:ser><c:idx val=""$i""/><c:order val=""$i""/><c:tx><c:v>$(ConvertTo-DocxText $s.name)</c:v></c:tx>")
        [void]$plot.Append((New-DocxFill -Color $s.color)).Append('<c:invertIfNegative val="0"/>')
        [void]$plot.Append((New-DocxChartData -Categories $Categories -Values ([double[]]$s.values) -Format '0'))
        [void]$plot.Append('</c:ser>')
    }
    [void]$plot.Append('<c:gapWidth val="60"/><c:overlap val="0"/><c:axId val="5001"/><c:axId val="5002"/></c:barChart>')
    [void]$plot.Append((New-DocxAxes -ValueTitle '% of application total data' -Format '0' -Max 100))
    New-DocxChartSpace -Title $Title -Subtitle $Subtitle -Plot $plot.ToString() -Legend
}

# Space savings as a waterfall: data before savings, each saving stepping down, data after savings. Built as stacked
# columns over an invisible base.
function New-DocxWaterfallChart {
    param($Savings)
    $tib  = [math]::Pow(1024, 4)
    $pre  = $Savings.preBytes / $tib; $comp = $Savings.compressionBytes / $tib; $dedup = $Savings.dedupeBytes / $tib; $post = $Savings.postBytes / $tib
    $cats = @('Capacity used (pre-savings)', 'Compression savings', 'Deduplication savings', 'Capacity used (post-savings)')
    $base = [double[]]@(0, ($pre - $comp), $post, 0)
    $vals = [double[]]@($pre, $comp, $dedup, $post)
    $colors = @($script:DocxColor.Gray, '2F7ED8', '2F7ED8', $script:DocxColor.Accent)
    $plot = [System.Text.StringBuilder]::new()
    [void]$plot.Append('<c:barChart><c:barDir val="col"/><c:grouping val="stacked"/><c:varyColors val="0"/>')
    [void]$plot.Append('<c:ser><c:idx val="0"/><c:order val="0"/><c:tx><c:v>Base</c:v></c:tx>').Append((New-DocxFill)).Append('<c:invertIfNegative val="0"/>')
    [void]$plot.Append((New-DocxChartData -Categories $cats -Values $base -Format '#,##0.00')).Append('</c:ser>')
    [void]$plot.Append('<c:ser><c:idx val="1"/><c:order val="1"/><c:tx><c:v>TiB</c:v></c:tx>').Append((New-DocxFill -Color $colors[0])).Append('<c:invertIfNegative val="0"/>')
    for ($i = 0; $i -lt 4; $i++) {
        [void]$plot.Append("<c:dPt><c:idx val=""$i""/><c:invertIfNegative val=""0""/><c:bubble3D val=""0""/>$(New-DocxFill -Color $colors[$i])</c:dPt>")
    }
    [void]$plot.Append('<c:dLbls><c:numFmt formatCode="#,##0.00 &quot;TiB&quot;" sourceLinked="0"/><c:spPr><a:noFill/><a:ln><a:noFill/></a:ln></c:spPr>')
    [void]$plot.Append((New-DocxChartText -Size 8 -Bold -Color 'FFFFFF'))
    [void]$plot.Append('<c:dLblPos val="ctr"/><c:showLegendKey val="0"/><c:showVal val="1"/><c:showCatName val="0"/><c:showSerName val="0"/><c:showPercent val="0"/><c:showBubbleSize val="0"/></c:dLbls>')
    [void]$plot.Append((New-DocxChartData -Categories $cats -Values $vals -Format '#,##0.00')).Append('</c:ser>')
    [void]$plot.Append('<c:gapWidth val="50"/><c:overlap val="100"/><c:axId val="5001"/><c:axId val="5002"/></c:barChart>')
    [void]$plot.Append((New-DocxAxes -ValueTitle 'Data (TiB)' -Format '#,##0'))
    New-DocxChartSpace -Title 'Space savings' -Subtitle 'Capacity used before and after compression and deduplication' -Plot $plot.ToString()
}

# Data reduction as a doughnut: stored data against what compression and deduplication saved.
function New-DocxDoughnutChart {
    param($Savings)
    $tib  = [math]::Pow(1024, 4)
    $cats = @('Stored (post-savings)', 'Saved')
    $vals = [double[]]@(($Savings.postBytes / $tib), ($Savings.totalBytes / $tib))
    $plot = [System.Text.StringBuilder]::new()
    [void]$plot.Append('<c:doughnutChart><c:varyColors val="1"/><c:ser><c:idx val="0"/><c:order val="0"/><c:tx><c:v>Data</c:v></c:tx>')
    $colors = @('5B9BE0', 'AECDF2')
    for ($i = 0; $i -lt 2; $i++) { [void]$plot.Append("<c:dPt><c:idx val=""$i""/><c:bubble3D val=""0""/>$(New-DocxFill -Color $colors[$i])</c:dPt>") }
    [void]$plot.Append('<c:dLbls><c:numFmt formatCode="0%" sourceLinked="0"/><c:spPr><a:noFill/><a:ln><a:noFill/></a:ln></c:spPr>')
    [void]$plot.Append((New-DocxChartText -Size 8 -Bold -Color $script:DocxColor.Text))
    [void]$plot.Append('<c:showLegendKey val="0"/><c:showVal val="0"/><c:showCatName val="0"/><c:showSerName val="0"/><c:showPercent val="1"/><c:showBubbleSize val="0"/><c:showLeaderLines val="0"/></c:dLbls>')
    [void]$plot.Append((New-DocxChartData -Categories $cats -Values $vals -Format '#,##0.00')).Append('</c:ser>')
    [void]$plot.Append('<c:firstSliceAng val="0"/><c:holeSize val="65"/></c:doughnutChart>')
    New-DocxChartSpace -Title ('{0}x reduction' -f (Format-SummaryNumber -Value $Savings.ratio -Decimals 2)) -Subtitle 'Share of pre-savings data' -Plot $plot.ToString() -Legend
}

# The inline drawing that shows chart part rId in the text. Size in inches.
function New-DocxChartDrawing {
    param([string]$RelationshipId, [int]$Id, [double]$Width, [double]$Height)
    $emu = 914400
    ('<w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="{0}" cy="{1}"/><wp:effectExtent l="0" t="0" r="0" b="0"/>' +
     '<wp:docPr id="{2}" name="Chart {2}"/><wp:cNvGraphicFramePr/><a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">' +
     '<a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" r:id="{3}"/>' +
     '</a:graphicData></a:graphic></wp:inline></w:drawing></w:r>') -f [math]::Round($Width * $emu), [math]::Round($Height * $emu), $Id, $RelationshipId
}

# ----- The document ---------------------------------------------------------------------------------------------

function New-DocxStyles {
    $c = $script:DocxColor
    ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
     '<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">' +
     '<w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Arial" w:eastAsia="Arial" w:hAnsi="Arial" w:cs="Arial"/><w:sz w:val="22"/><w:szCs w:val="22"/><w:lang w:val="en-US" w:eastAsia="en-US" w:bidi="ar-SA"/></w:rPr></w:rPrDefault>' +
     '<w:pPrDefault><w:pPr><w:spacing w:after="200" w:line="276" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults>' +
     '<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/><w:pPr><w:spacing w:after="120"/></w:pPr><w:rPr><w:rFonts w:ascii="Arial" w:eastAsia="Arial" w:hAnsi="Arial" w:cs="Arial"/><w:color w:val="{0}"/><w:sz w:val="20"/></w:rPr></w:style>' +
     '<w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before="0" w:after="80" w:line="240" w:lineRule="auto"/><w:contextualSpacing/></w:pPr><w:rPr><w:b/><w:kern w:val="28"/><w:sz w:val="48"/><w:szCs w:val="48"/></w:rPr></w:style>' +
     '<w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:keepLines/><w:spacing w:before="360" w:after="120"/><w:outlineLvl w:val="0"/></w:pPr><w:rPr><w:b/><w:bCs/><w:sz w:val="30"/><w:szCs w:val="30"/></w:rPr></w:style>' +
     '<w:style w:type="paragraph" w:styleId="Heading2"><w:name w:val="heading 2"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr><w:keepNext/><w:keepLines/><w:spacing w:before="240" w:after="80"/><w:outlineLvl w:val="1"/></w:pPr><w:rPr><w:b/><w:bCs/><w:color w:val="{1}"/><w:sz w:val="23"/><w:szCs w:val="23"/></w:rPr></w:style>' +
     '<w:style w:type="paragraph" w:styleId="ListBullet"><w:name w:val="List Bullet"/><w:basedOn w:val="Normal"/><w:pPr><w:numPr><w:numId w:val="1"/></w:numPr><w:spacing w:after="60"/><w:contextualSpacing/></w:pPr></w:style>' +
     '<w:style w:type="paragraph" w:styleId="Footer"><w:name w:val="footer"/><w:basedOn w:val="Normal"/><w:pPr><w:spacing w:after="0"/></w:pPr><w:rPr><w:color w:val="{2}"/><w:sz w:val="16"/></w:rPr></w:style>' +
     '<w:style w:type="table" w:default="1" w:styleId="TableNormal"><w:name w:val="Normal Table"/><w:uiPriority w:val="99"/><w:semiHidden/><w:unhideWhenUsed/><w:tblPr><w:tblInd w:w="0" w:type="dxa"/><w:tblCellMar><w:top w:w="0" w:type="dxa"/><w:left w:w="108" w:type="dxa"/><w:bottom w:w="0" w:type="dxa"/><w:right w:w="108" w:type="dxa"/></w:tblCellMar></w:tblPr></w:style>' +
     '</w:styles>') -f $c.Text, $c.Accent, $c.Muted
}

$DocxNumbering = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">' +
    '<w:abstractNum w:abstractNumId="0"><w:multiLevelType w:val="singleLevel"/><w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="bullet"/><w:lvlText w:val="&#8226;"/><w:lvlJc w:val="left"/>' +
    '<w:pPr><w:ind w:left="360" w:hanging="360"/></w:pPr><w:rPr><w:rFonts w:ascii="Arial" w:hAnsi="Arial"/></w:rPr></w:lvl></w:abstractNum><w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num></w:numbering>'

function New-DocxFooter {
    param([string]$Text)
    ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:ftr xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:p><w:pPr><w:pStyle w:val="Footer"/><w:jc w:val="right"/></w:pPr>' +
     '<w:r><w:t xml:space="preserve">{0}  ·  Page </w:t></w:r><w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText xml:space="preserve"> PAGE </w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>1</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r></w:p></w:ftr>') -f (ConvertTo-DocxText $Text)
}

# The width of text in Arial Bold at a size in points, in dxa, with 15% to spare (Word sets it a little wider, and cell spacing takes some).
$DocxBoldWidths = [System.Collections.Generic.Dictionary[char, int]]::new()
foreach ($pair in @(
        ' 278', '( 333', ') 333', '% 889', '- 333', '– 556', '< 584', '. 278', ', 278', '/ 278', ': 333', '& 722',
        'A 722', 'B 722', 'C 722', 'D 722', 'E 667', 'F 611', 'G 778', 'H 722', 'I 278', 'J 556', 'K 722', 'L 611', 'M 833',
        'N 722', 'O 778', 'P 667', 'Q 778', 'R 722', 'S 667', 'T 611', 'U 722', 'V 667', 'W 944', 'X 667', 'Y 667', 'Z 611',
        'a 556', 'b 611', 'c 556', 'd 611', 'e 556', 'f 333', 'g 611', 'h 611', 'i 278', 'j 278', 'k 556', 'l 278', 'm 889',
        'n 611', 'o 611', 'p 611', 'q 611', 'r 389', 's 556', 't 333', 'u 611', 'v 556', 'w 778', 'x 556', 'y 556', 'z 500')) {
    $DocxBoldWidths[$pair[0]] = [int]$pair.Substring(2)
}
function Measure-DocxText {
    param([string]$Text, [double]$Size)
    $em = 0
    foreach ($ch in $Text.ToCharArray()) {
        $w = 0
        $em += if ([char]::IsDigit($ch)) { 556 } elseif ($script:DocxBoldWidths.TryGetValue($ch, [ref]$w)) { $w } else { 667 }
    }
    [int][math]::Ceiling($em / 1000 * $Size * 20 * 1.15)
}

# The protection table: Application, Volumes, then the snapshot frequency, retention and disaster recovery columns.
# Each group is labeled over a thin dark rule, with a white gutter between groups; shares are shaded blue by size,
# and unprotected shares orange, since they are a risk rather than coverage.
function New-DocxProtectionTable {
    param($Protection)
    $c = $script:DocxColor
    $groups = @(@(
        @{ Label = 'Snapshot frequency (RPO)'; Columns = @($Protection.freqColumns | ForEach-Object -Process { $_.label }); Values = { param($a) $a.freq } }
        @{ Label = 'Local snapshot retention'; Columns = @($Protection.retainColumns | ForEach-Object -Process { $_.label }); Values = { param($a) $a.retain } }
        @{ Label = 'Disaster recovery'; Columns = @('Replicated', 'Local only', 'Unprotected'); Values = { param($a) $a.replicated, $a.local, $a.unprotected }; Warm = 2; Unit = 1.1 }
        @{ Label = 'Replication'; Columns = @(if ($null -ne (Get-FieldValue -Object $Protection.all -Name 'replication')) { 'Status' }); Values = { param($a) , $a.replication }; Status = $true }
    ) | Where-Object -FilterScript { $_.Columns.Count })
    $nData   = 0; foreach ($g in $groups) { $nData += $g.Columns.Count }
    # Widths from the labels, measured in Arial Bold, so a column label never wraps: each column fits its label
    # (8 pt), each group its label (8.5 pt) on two lines, and Application its longest name (9 pt). Short of room,
    # group labels may take more lines, then Application gives up width; with far too many columns everything
    # shrinks (and the shares go to 8 pt).
    $pad    = 180    # cell margins, cell spacing and a little slack
    $gutter = 100
    $widest = { param([string[]]$Texts, [double]$Size) ($Texts | ForEach-Object -Process { Measure-DocxText -Text $_ -Size $Size } | Measure-Object -Maximum).Maximum + $pad }
    $twoLines = {
        param([string]$Label, [double]$Size)
        $words = $Label -split ' '
        $best = Measure-DocxText -Text $Label -Size $Size
        for ($i = 1; $i -lt $words.Count; $i++) {
            $best = [math]::Min($best, [math]::Max((Measure-DocxText -Text ($words[0..($i - 1)] -join ' ') -Size $Size), (Measure-DocxText -Text ($words[$i..($words.Count - 1)] -join ' ') -Size $Size)))
        }
        $best + $pad
    }
    $appMin   = 1100
    $appWidth = [math]::Max($appMin, [math]::Min(2000, (& $widest (@(@($Protection.apps).name) + 'Application') 9)))
    $volWidth = & $widest @('Volumes', '000') 8
    $need = 0; $want = 0
    foreach ($g in $groups) {
        if (-not $g.ContainsKey('Warm')) { $g.Warm = -1 }
        $n = $g.Columns.Count
        $g.Width = [math]::Max(700, (& $widest $g.Columns 8))                                                 # columns
        if ($g.ContainsKey('Status')) { $g.Width = [math]::Max($g.Width, (& $widest @('Synchronous*') 9)) }   # status words
        $g.Width = [math]::Max($g.Width, [math]::Ceiling((& $widest ($g.Label -split ' ') 8.5) / $n))         # longest word
        $g.Want  = [math]::Max($g.Width, [math]::Ceiling((& $twoLines $g.Label 8.5) / $n))                    # two lines
        $need += $g.Width * $n; $want += $g.Want * $n
    }
    $room = 9648 - $appWidth - $volWidth - $gutter * $groups.Count
    if ($need -gt $room -and $appWidth -gt $appMin) {
        $give = [math]::Min($appWidth - $appMin, $need - $room)
        $appWidth -= $give; $room += $give
    }
    $size = 9
    if ($want -le $room) {
        foreach ($g in $groups) { $g.Width = $g.Want }
        $extra = [math]::Floor(($room - $want) / [math]::Max(1, $nData))
        foreach ($g in $groups) { $g.Width += $extra }
    }
    elseif ($need -le $room) {
        # Part of the way to two-line group labels, in proportion.
        $f = ($room - $need) / ($want - $need)
        foreach ($g in $groups) { $g.Width = [int][math]::Floor($g.Width + ($g.Want - $g.Width) * $f) }
    }
    else {
        foreach ($g in $groups) { $g.Width = [int][math]::Floor($g.Width * $room / $need) }
        $size = 8
    }
    $widths = @($appWidth, $volWidth) + @(foreach ($g in $groups) { $gutter; foreach ($col in $g.Columns) { $g.Width } })

    # Rules only on unshaded cells (the header, Application and Volumes); the shares are tiles with white gaps
    # between them, and the rule above All data is a thin dark row.
    $rule  = "$($c.Head):8"     # under group labels
    $heavy = "$($c.Head):12"    # under the column labels
    $hair  = "$($c.Rule):4"     # between rows, under Application and Volumes
    $blank = 'F3F5F7'           # a share of none
    # The cells have no top or bottom margin: Word paints a shaded cell's margins apart from its text, and at some
    # zoom levels a hairline seam shows between them. A body row's height comes from an exact line height instead,
    # and a header cell's from paragraph spacing.
    $text  = { param($t, [string]$Color, [double]$Size, [switch]$Bold, [string]$Align = 'center', [switch]$Body)
        $run = New-DocxRun -Text $t -Bold:$Bold -Color $Color -Size $Size -NoProof
        if ($Body) { New-DocxParagraph -Runs $run -Align $Align -Before 0 -After 0 -LineExact 17 }
        else { New-DocxParagraph -Runs $run -Align $Align -Before 3 -After 3 -Tight } }
    $gap   = { New-DocxCell -Width $gutter -TopBorder nil -BottomBorder nil -Paragraphs (New-DocxParagraph -Runs '' -After 0 -Tight) }
    $share = {
        param($Pct, [int]$Width, [bool]$Warm, [bool]$Total)
        $p = [double]$Pct
        $fill = $blank
        $ramp = if ($Warm) { $script:DocxHeatWarm } else { $script:DocxHeat }
        if ($p -gt 0) { foreach ($step in $ramp) { if ($p -lt $step[0]) { $fill = $step[1]; break } } }
        $color = if ($p -ge 75) { 'FFFFFF' } elseif ($p -le 0) { $c.Muted } else { $c.Text }
        New-DocxCell -Width $Width -Fill $fill -Paragraphs (& $text (Format-SummaryShare $p) $color $size -Bold:($Total -or $p -ge 75) -Body)
    }
    # A replication status: the worst level of the row's volumes, filled as the fleet grid fills it; * when stale.
    $status = {
        param($Replication, [int]$Width, [bool]$Total)
        $fill = $script:FleetLevelFill[[string]$Replication.tone]
        $color = if ($Replication.tone -eq 'na') { $c.Muted } else { $c.Text }
        New-DocxCell -Width $Width -Fill $fill -Paragraphs (& $text ($Replication.status + $(if ($Replication.stale) { '*' } else { '' })) $color $size -Bold:$Total -Body)
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    $top = (New-DocxCell -Width $appWidth -VMerge restart -VAlign bottom -Paragraphs (& $text 'Application' $c.Text 8 -Bold -Align left)) +
           (New-DocxCell -Width $volWidth -VMerge restart -VAlign bottom -Paragraphs (& $text 'Volumes' $c.Text 8 -Bold -Align right))
    $sub = (New-DocxCell -Width $appWidth -VMerge continue -BottomBorder $heavy -Paragraphs (New-DocxParagraph -Runs '' -After 0 -Tight)) +
           (New-DocxCell -Width $volWidth -VMerge continue -BottomBorder $heavy -Paragraphs (New-DocxParagraph -Runs '' -After 0 -Tight))
    foreach ($g in $groups) {
        $top += & $gap
        $top += New-DocxCell -Width ($g.Width * $g.Columns.Count) -Span $g.Columns.Count -BottomBorder $rule -VAlign bottom -Paragraphs (& $text $g.Label $c.Text 8.5 -Bold)
        $sub += & $gap
        foreach ($col in $g.Columns) { $sub += New-DocxCell -Width $g.Width -TopBorder nil -BottomBorder $heavy -VAlign bottom -Paragraphs (& $text $col $c.SubHead 8 -Bold) }
    }
    $rows.Add($top)
    $rows.Add($sub)
    $apps = @($Protection.apps)
    for ($r = 0; $r -lt $apps.Count; $r++) {
        $a = $apps[$r]
        $under = if ($r -lt $apps.Count - 1) { $hair } else { '' }
        $cells = (New-DocxCell -Width $appWidth -BottomBorder $under -Paragraphs (& $text $a.name $c.Text $size -Bold -Align left -Body)) +
                 (New-DocxCell -Width $volWidth -BottomBorder $under -Paragraphs (& $text ([string]$a.volumes) $c.Muted $size -Align right -Body))
        foreach ($g in $groups) {
            $cells += & $gap
            $values = @(& $g.Values $a)
            for ($i = 0; $i -lt $values.Count; $i++) { $cells += if ($g.ContainsKey('Status')) { & $status $values[$i] $g.Width $false } else { & $share $values[$i] $g.Width ($i -eq $g.Warm) $false } }
        }
        $rows.Add($cells)
    }
    # The rule above All data: a thin row of dark cells (gutters stay white).
    $thin  = '<w:p><w:pPr><w:spacing w:before="0" w:after="0" w:line="20" w:lineRule="exact"/></w:pPr></w:p>'
    $ruled = (New-DocxCell -Width $appWidth -Fill $c.Head -Paragraphs $thin) + (New-DocxCell -Width $volWidth -Fill $c.Head -Paragraphs $thin)
    foreach ($g in $groups) {
        $ruled += New-DocxCell -Width $gutter -Paragraphs $thin
        foreach ($col in $g.Columns) { $ruled += New-DocxCell -Width $g.Width -Fill $c.Head -Paragraphs $thin }
    }
    $rows.Add(@{ Cells = $ruled; Height = 30 })
    $a = $Protection.all
    $cells = (New-DocxCell -Width $appWidth -Paragraphs (& $text $a.name $c.Text $size -Bold -Align left -Body)) +
             (New-DocxCell -Width $volWidth -Paragraphs (& $text ([string]$a.volumes) $c.Muted $size -Bold -Align right -Body))
    foreach ($g in $groups) {
        $cells += & $gap
        $values = @(& $g.Values $a)
        for ($i = 0; $i -lt $values.Count; $i++) { $cells += if ($g.ContainsKey('Status')) { & $status $values[$i] $g.Width $true } else { & $share $values[$i] $g.Width ($i -eq $g.Warm) $true } }
    }
    $rows.Add($cells)
    New-DocxTable -Widths $widths -Rows $rows.ToArray() -HeaderRows 2 -Borders Spaced
}

# Replication status, as the page shows it (summary.js replicationStatus): how many volume collections need
# attention, whether that's stale, and a row for each one at warning or critical (or never read), silenced ones marked.
function New-DocxReplicationStatus {
    param($Replication)
    $c = $script:DocxColor; $rep = $Replication
    $out = [System.Text.StringBuilder]::new()
    [void]$out.Append((New-DocxParagraph -Style 'Heading2' -Runs (New-DocxRun -Text 'Replication status')))
    if (-not $rep.available) {
        [void]$out.Append((New-DocxParagraph -Runs (New-DocxRun -Text $rep.reason -Color $c.Muted -Size 9.5)))
        return $out.ToString()
    }
    [void]$out.Append((New-DocxParagraph -Runs (New-DocxRun -Text $rep.text)))
    if ($rep.note) { [void]$out.Append((New-DocxParagraph -Runs (New-DocxRun -Text $rep.note -Color $c.Muted -Size 9.5))) }
    $rows = @($rep.collections | Where-Object -FilterScript { $_.tone -in 'crit', 'warn' -or $_.level -eq 'unread' })
    if ($rows.Count -eq 0) { return $out.ToString() }
    $w = @(1900, 1300, 1100, 1650, 1300, 900, 1498)
    $head = { param($t, $wd, $align = 'left') New-DocxCell -Width $wd -Fill $c.Head -Paragraphs (New-DocxParagraph -Runs (New-DocxRun -Text $t -Bold -Color 'FFFFFF' -Size 8) -Align $align -Before 2 -After 2 -Tight) }
    $cell = { param($t, $wd, $align = 'left', $fill, [string]$color) New-DocxCell -Width $wd -Fill $fill -Paragraphs (New-DocxParagraph -Runs (New-DocxRun -Text $t -Size 8.5 -Color $color -NoProof) -Align $align -Before 2 -After 2 -Tight) }
    $trows = @((& $head 'Volume collection' $w[0]) + (& $head 'Partner' $w[1]) + (& $head 'Status' $w[2]) + (& $head 'Why' $w[3]) + (& $head 'Lag' $w[4] 'right') + (& $head 'Impacted volumes' $w[5] 'right') + (& $head 'Note' $w[6]))
    foreach ($r in $rows) {
        $note = $(if ($r.detail) { "$($r.detail) " } else { '' }) + $(if ($null -ne $r.silence) {
            $until = [datetime]::MinValue
            'Silenced: {0}, until {1}' -f $r.silence.reason, $(if ([datetime]::TryParseExact([string]$r.silence.untilDate, 'yyyy-MM-dd', $script:invariant, 'None', [ref]$until)) { $until.ToString('d MMM yyyy', $script:invariant) } else { $r.silence.untilDate })
        }
        else { '' })
        $lag = if ($r.lagText) { $r.lagText + $(if ($r.intervalText) { " (every $($r.intervalText))" } else { '' }) } else { [string][char]0x2014 }
        $trows += (& $cell $r.name $w[0]) + (& $cell $(if ($r.partner) { $r.partner } else { [string][char]0x2014 }) $w[1]) +
                  (& $cell ($r.status + $(if ($r.stale) { ' (stale)' } else { '' })) $w[2] 'left' $script:FleetLevelFill[[string]$r.tone]) +
                  (& $cell ([string]$r.reason) $w[3]) + (& $cell $lag $w[4] 'right') + (& $cell ([string]$r.impacted) $w[5] 'right') + (& $cell $note $w[6] 'left' $null $c.Muted)
    }
    [void]$out.Append((New-DocxTable -Widths $w -Rows $trows -HeaderRows 1))
    $out.ToString()
}

# The whole document as bytes.
function New-SummaryDocx {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)] $Summary)

    $charts = [System.Collections.Generic.List[string]]::new()
    $part = New-SummaryDocxBody -Summary $Summary -Charts $charts
    New-DocxPackage -Body $part.Body -FinalSection $part.Final -Charts $charts -Title "$($Summary.title) - $($Summary.group)" -Subject $Summary.array -Footer "$($Summary.group) executive summary"
}

# An array's summary as document body XML (Body), ending before its last section's properties (Final, a
# <w:sectPr>), so summaries can follow one another in one document. Charts are added to -Charts (chart1.xml ...).
# -Anchor puts a bookmark of that name on the title; -BackAnchor adds a link back to that bookmark.
function New-SummaryDocxBody {
    param(
        [Parameter(Mandatory)] $Summary,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[string]]$Charts,
        [string]$Anchor, [int]$BookmarkId, [string]$BackAnchor, [string]$BackText = 'Back to the fleet overview'
    )

    $s = $Summary; $c = $script:DocxColor
    $body   = [System.Text.StringBuilder]::new()
    $charts = $Charts
    $muted  = { param($t) New-DocxParagraph -Runs (New-DocxRun -Text $t -Color $c.Muted -Size 9.5) }
    $when   = [datetime]::Parse($s.generatedAt, $script:invariant)
    # Sections left out (-SummaryHide) are not written, and the numbered ones renumber.
    $hide    = @($s.hide)
    $shown   = { param([string]$Section) $Section -notin $hide }
    $counter = @{ Section = 0; Chart = 0 }
    $numbered = { param([string]$Text) $counter.Section++; New-DocxParagraph -Style 'Heading1' -Runs (New-DocxRun -Text ('{0}. {1}' -f $counter.Section, $Text)) }

    # Title and source line
    $titleRuns = @(New-DocxRun -Text $s.title)
    if ($Anchor) { $titleRuns = @(New-DocxBookmark -Name $Anchor -Id $BookmarkId) + $titleRuns }
    [void]$body.Append((New-DocxParagraph -Style 'Title' -Runs $titleRuns))
    $details = "Array group: $($s.group)"
    if ($s.group -ne $s.array) { $details += " ($($s.array))" }
    if ($s.model) { $details += "  ·  $($s.model)" }
    if ($s.version) { $details += "  ·  NimbleOS $($s.version)" }
    [void]$body.Append((New-DocxParagraph -After 0 -Runs (New-DocxRun -Text $details -Color $c.Muted -Size 9.5)))
    $source = 'Source: HPE Storage Dashboard, generated {0}' -f $when.ToString('d MMMM yyyy', $script:invariant)
    [void]$body.Append((New-DocxParagraph -After 6 -Runs (New-DocxRun -Text $source -Color $c.Muted -Size 9.5)))
    if ($BackAnchor) { [void]$body.Append((New-DocxParagraph -After 6 -Runs (New-DocxLink -Text "$([char]0x2191) $BackText" -Anchor $BackAnchor -Size 9))) }
    if ($s.stale) {
        $last = if ($s.collectedAt) { ([datetime]::Parse($s.collectedAt, $script:invariant)).ToString('d MMMM yyyy HH:mm', $script:invariant) } else { 'never' }
        [void]$body.Append((New-DocxParagraph -After 6 -Runs (New-DocxRun -Text "The array could not be read in the last collection ($($s.status)); figures are from the last successful read ($last)." -Bold -Color 'B45309' -Size 9.5)))
    }
    [void]$body.Append((New-DocxParagraph -After 8 -Runs ''))

    # Tiles
    $tile = {
        param($Value, $Label, $Sub)
        New-DocxCell -Width $width -Fill $c.TileFill -Paragraphs @(
            (New-DocxParagraph -Before 6 -After 2 -Runs (New-DocxRun -Text $Value -Bold -Color $c.Accent -Size 17)),
            (New-DocxParagraph -After 1 -Runs (New-DocxRun -Text $Label -Bold -Size 9)),
            (New-DocxParagraph -After 6 -Runs (New-DocxRun -Text $Sub -Color $c.Muted -Size 8))
        )
    }
    $sv = $s.savings
    $tiles = @(
        if (& $shown 'SpaceSavings') {
            @{ Value = $(if ($sv.available -and $sv.ratio) { '{0}x' -f (Format-SummaryNumber -Value $sv.ratio -Decimals 2) } else { '—' }); Label = 'Data reduction'; Sub = 'Compression + deduplication' }
            @{ Value = $(if ($sv.available) { Format-SummarySize -Bytes $sv.totalBytes -Short } else { '—' }); Label = 'Capacity saved'; Sub = $(if ($sv.available) { '{0}% of pre-savings data' -f [math]::Round($sv.totalPct) } else { 'Not collected yet' }) }
        }
        if (& $shown 'SupportCases') { @{ Value = [string]$s.support.cases; Label = 'Open support cases'; Sub = 'Tracked with HPE support' } }
        if (& $shown 'Recommendation') { @{ Value = $s.recommendation.headline; Label = $s.recommendation.label; Sub = $(if ($s.recommendation.detail) { $s.recommendation.detail } else { ' ' }) } }
    )
    if ($tiles.Count) {
        $width = [int](9648 / $tiles.Count)
        $cells = ''
        foreach ($t in $tiles) { $cells += & $tile $t.Value $t.Label $t.Sub }
        [void]$body.Append((New-DocxTable -Widths @($tiles | ForEach-Object -Process { $width }) -Rows @($cells) -Borders Tiles))
    }

    # Key findings
    if ('KeyFindings' -notin $hide) {
        [void]$body.Append((New-DocxParagraph -Style 'Heading1' -Runs (New-DocxRun -Text 'Key findings')))
        foreach ($f in $s.findings) { [void]$body.Append((New-DocxBullet -Item $f)) }
    }

    # 1. Capacity and performance
    $cap = $s.capacity; $perf = $s.performance
    $showCap = & $shown 'Capacity'; $showPerf = & $shown 'Performance'
    $line = { param($label, $value) New-DocxParagraph -After 2 -Runs @((New-DocxRun -Text "$label`: " -Bold), (New-DocxRun -Text $value)) }
    if ($showCap -or $showPerf) {
        [void]$body.Append((& $numbered $(if ($showCap -and $showPerf) { 'Capacity and performance' } elseif ($showCap) { 'Capacity' } else { 'Performance' })))
    }
    if ($showCap -and $null -ne $cap.usedPct) {
        [void]$body.Append((& $line 'Capacity' ('{0} used of {1} ({2}% full, {3}% free)' -f (Format-SummarySize $cap.usedBytes), (Format-SummarySize $cap.capacityBytes), [math]::Round($cap.usedPct), (Format-SummaryNumber -Value $cap.freePct -Decimals 1))))
        $growth = switch ($cap.state) {
            'growing' {
                $g = '{0} a day over the last {1} days' -f (Format-SummarySize -Bytes $cap.growthPerDay -Short), $cap.windowDays
                if ($null -ne $cap.daysToWarning -and $cap.daysToWarning -gt 0) { $g += '; warning level ({0}% free) in about {1} days' -f $cap.warningPct, [math]::Round($cap.daysToWarning) }
                if ($cap.fullDate) { $g += '; full in about {0} days ({1})' -f [math]::Round($cap.daysToFull), ([datetime]$cap.fullDate).ToString('d MMMM yyyy', $script:invariant) }
                $g
            }
            'flat' { 'Not growing over the last {0} days' -f $cap.windowDays }
            default { 'Not enough history yet' }
        }
        [void]$body.Append((& $line 'Growth' $growth))
    }
    elseif ($showCap) {
        [void]$body.Append((& $muted 'Capacity not read yet.'))
    }
    if ($showPerf) {
    [void]$body.Append((New-DocxParagraph -Before 6 -After 2 -Runs (New-DocxRun -Text ('Performance, {0}, {1}' -f (Format-SummaryPeriod $perf.days), $perf.window) -Bold -Color $c.Accent)))
    if ($perf.samples) {
        [void]$body.Append((& $line 'IOPS' ('{0} average, {1} peak' -f (Format-SummaryNumber $perf.avgIops), (Format-SummaryNumber $perf.peakIops))))
        [void]$body.Append((& $line 'Throughput' ('{0} average, {1} peak' -f (Format-SummaryRate $perf.avgThroughput), (Format-SummaryRate $perf.peakThroughput))))
        [void]$body.Append((& $line 'Latency' ('{0} average, {1} at the 95th percentile' -f (Format-SummaryLatency $perf.avgLatencyUs), (Format-SummaryLatency $perf.p95LatencyUs))))
        [void]$body.Append((& $line 'Queue depth' ('{0} average, {1} peak' -f (Format-SummaryQueueDepth $perf.avgQueueDepth), (Format-SummaryQueueDepth $perf.peakQueueDepth))))
        [void]$body.Append((& $line 'Performance spikes' ('{0} in the {1}' -f $perf.spikes, (Format-SummaryPeriod $perf.spikeDays))))
    }
    else {
        [void]$body.Append((& $muted "No performance samples on $($perf.window) yet."))
    }
    if ($null -ne $s.notes.cpuPercent) { [void]$body.Append((& $line 'Controller CPU' ('About {0}% (from InfoSight)' -f [math]::Round($s.notes.cpuPercent)))) }
    }
    if (($showCap -or $showPerf) -and (& $shown 'Recommendation') -and -not $s.recommendation.derived) {
        [void]$body.Append((& $line 'InfoSight recommendation' ('{0}{1}' -f $s.recommendation.headline, $(if ($s.recommendation.detail) { " ($($s.recommendation.detail))" } else { '' }))))
    }

    # 2. Open support cases (typed in; "No open support cases." by default)
    if (& $shown 'SupportCases') {
    [void]$body.Append((& $numbered 'Open support cases'))
    foreach ($o in ($s.support.text -split "`n")) { if ($o.Trim()) { [void]$body.Append((New-DocxParagraph -Runs (New-DocxRun -Text $o.Trim()))) } }
    }

    # 3. Space savings
    if (& $shown 'SpaceSavings') {
    [void]$body.Append((& $numbered 'Space savings'))
    if ($sv.available) {
        [void]$body.Append((& $muted 'How much data the array holds before and after data reduction.'))
        $row = {
            param($Label, $Bytes, $Pct, [switch]$Total, [switch]$Minus)
            $tib = Format-SummaryNumber -Value ($Bytes / [math]::Pow(1024, 4)) -Decimals 2
            if ($Minus) { $tib = "$([char]0x2212)$tib" }
            $fill = if ($Total) { $c.TileFill } else { $null }
            $mk = { param($t, $align) New-DocxParagraph -Runs $(if ($Total) { New-DocxRun -Text $t -Bold -Size 9.5 } else { New-DocxRun -Text $t -Size 9.5 }) -Align $align -After 0 -Tight }
            (New-DocxCell -Width 5184 -Fill $fill -Paragraphs (& $mk $Label 'left')) +
            (New-DocxCell -Width 2232 -Fill $fill -Paragraphs (& $mk $tib 'right')) +
            (New-DocxCell -Width 2232 -Fill $fill -Paragraphs (& $mk ('{0}%' -f (Format-SummaryNumber -Value $Pct -Decimals 1)) 'right'))
        }
        $head = { param($t, $w, $align) New-DocxCell -Width $w -Fill $c.Head -Paragraphs (New-DocxParagraph -Runs (New-DocxRun -Text $t -Bold -Color 'FFFFFF' -Size 9) -Align $align -After 0 -Tight) }
        $rows = @(
            ((& $head 'Measure' 5184 'left') + (& $head 'Data (TiB)' 2232 'right') + (& $head '% of pre-savings' 2232 'right')),
            (& $row 'Capacity used (pre-savings)' $sv.preBytes 100),
            (& $row 'Compression savings' $sv.compressionBytes $sv.compressionPct -Minus),
            (& $row 'Deduplication savings' $sv.dedupeBytes $sv.dedupePct -Minus),
            (& $row 'Total savings' $sv.totalBytes $sv.totalPct -Minus -Total),
            (& $row 'Capacity used (post-savings)' $sv.postBytes $sv.postPct -Total)
        )
        [void]$body.Append((New-DocxTable -Widths @(5184, 2232, 2232) -Rows $rows -HeaderRows 1))
        if ($sv.ratio) {
            $pre = Format-SummaryNumber -Value ($sv.preBytes / [math]::Pow(1024, 4)) -Decimals 2
            $post = Format-SummaryNumber -Value ($sv.postBytes / [math]::Pow(1024, 4)) -Decimals 2
            $ratio = Format-SummaryNumber -Value $sv.ratio -Decimals 2
            [void]$body.Append((New-DocxParagraph -Before 6 -Runs @(
                (New-DocxRun -Text 'Data reduction ratio: ' -Bold),
                (New-DocxRun -Text "$pre ÷ $post = ${ratio}x. Every $ratio TiB written takes about 1 TiB of physical space.")
            )))
        }
    }
    else {
        [void]$body.Append((& $muted 'Not available yet: the array''s savings figures are read with the detail data (every few minutes after startup).'))
    }
    }

    # 4. Data protection by application
    $prot = $s.protection
    if (& $shown 'Protection') {
    [void]$body.Append((& $numbered 'Data protection by application'))
    if ($prot.available) {
        [void]$body.Append((& $muted 'Volumes are grouped into applications by their performance policy''s application category. Each value is the share of that application''s data (used space, volumes and snapshots) in the category. Darker cells mean a larger share.'))
        [void]$body.Append((New-DocxProtectionTable -Protection $prot))
        [void]$body.Append((New-DocxParagraph -Before 4 -Runs (New-DocxRun -Text '"–" = none   ·   "<0.01%" = next to nothing   ·   Frequency is the shortest snapshot interval of the volume''s collection, retention the longest. Replicated, local only and unprotected add up to 100%; unprotected is shaded orange.' -Color $c.Muted -Size 8)))
        $excluded = Get-FieldValue -Object $prot -Name 'excluded'
        $excludedText = if ($null -ne $excluded) { Get-FieldValue -Object $excluded -Name 'text' }
        if ($excludedText) { [void]$body.Append((New-DocxParagraph -Before 2 -Runs (New-DocxRun -Text $excludedText -Color $c.Muted -Size 8))) }
        [void]$body.Append((New-DocxParagraph -Style 'Heading2' -Runs (New-DocxRun -Text 'What the table shows')))
        foreach ($note in $s.protectionNotes) { [void]$body.Append((New-DocxBullet -Item $note)) }
    }
    else {
        [void]$body.Append((& $muted $prot.reason))
    }
    $replication = Get-FieldValue -Object $prot -Name 'replication'
    if ($null -ne $replication) { [void]$body.Append((New-DocxReplicationStatus -Replication $replication)) }
    }

    # Appendix: charts, on landscape pages
    $chartSavings = (& $shown 'SpaceSavings') -and $sv.available -and $sv.preBytes -gt 0
    $chartProtection = (& $shown 'Protection') -and $prot.available -and @($prot.apps).Count
    $hasCharts = (& $shown 'Appendix') -and ($chartSavings -or $chartProtection)
    if ($hasCharts) {
        [void]$body.Append('<w:p><w:pPr><w:sectPr><w:footerReference w:type="default" r:id="rIdFooter"/><w:pgSz w:w="12240" w:h="15840"/><w:pgMar w:top="1152" w:right="1296" w:bottom="1152" w:left="1296" w:header="720" w:footer="720" w:gutter="0"/><w:cols w:space="720"/></w:sectPr></w:pPr></w:p>')
        [void]$body.Append((New-DocxParagraph -Style 'Heading1' -Runs (New-DocxRun -Text 'Appendix: charts')))
        [void]$body.Append((& $muted 'The figures above as charts, for reference.'))
        if ($chartSavings) {
            $counter.Chart++
            [void]$body.Append((New-DocxParagraph -Style 'Heading2' -Runs (New-DocxRun -Text "A$($counter.Chart). Space savings")))
            $charts.Add((New-DocxWaterfallChart -Savings $sv))
            $first = New-DocxChartDrawing -RelationshipId "rIdChart$($charts.Count)" -Id $charts.Count -Width 6.6 -Height 3.1
            $charts.Add((New-DocxDoughnutChart -Savings $sv))
            $second = New-DocxChartDrawing -RelationshipId "rIdChart$($charts.Count)" -Id $charts.Count -Width 2.8 -Height 3.1
            [void]$body.Append((New-DocxParagraph -Runs @($first, $second)))
        }
        if ($chartProtection) {
            $counter.Chart++
            [void]$body.Append((New-DocxParagraph -Style 'Heading2' -Runs (New-DocxRun -Text "A$($counter.Chart). Data protection")))
            $apps = @($prot.apps | Select-Object -First $script:DocxSeriesColors.Count)
            $seriesOf = {
                param([scriptblock]$ValuesOf)
                $i = 0
                @(foreach ($a in $apps) { @{ name = $a.name; color = $script:DocxSeriesColors[$i++]; values = [double[]]@(& $ValuesOf $a) } })
            }
            $sets = @(
                @{ title = 'RPO'; cats = @($prot.freqColumns | ForEach-Object -Process { $_.label }); values = { param($a) $a.freq }; axis = 'Snapshot schedule intervals' },
                @{ title = 'Local retention configuration'; cats = @($prot.retainColumns | ForEach-Object -Process { $_.label }); values = { param($a) $a.retain }; axis = 'Snapshot schedule retention period' },
                @{ title = 'Disaster recovery'; cats = @('Unprotected', 'Local only', 'Replicated'); values = { param($a) $a.unprotected, $a.local, $a.replicated }; axis = '' }
            )
            foreach ($set in $sets) {
                # With no snapshot schedules there are no columns: still draw the chart, one empty column, as the page does.
                if ($set.cats.Count -eq 0) { $set.cats = @('No snapshot schedules'); $set.values = { param($a) 0.0 } }
                $charts.Add((New-DocxGroupedChart -Title $set.title -Subtitle ('Applications derived from the volume performance policy' + $(if ($set.axis) { "  ·  $($set.axis)" } else { '' })) -Categories $set.cats -Series (& $seriesOf $set.values)))
                [void]$body.Append((New-DocxParagraph -After 6 -Runs (New-DocxChartDrawing -RelationshipId "rIdChart$($charts.Count)" -Id $charts.Count -Width 9.6 -Height 2.9)))
            }
        }
        $finalSection = '<w:sectPr><w:footerReference w:type="default" r:id="rIdFooter"/><w:pgSz w:w="15840" w:h="12240" w:orient="landscape"/><w:pgMar w:top="1008" w:right="1008" w:bottom="1008" w:left="1008" w:header="720" w:footer="720" w:gutter="0"/><w:cols w:space="720"/></w:sectPr>'
    }
    else {
        $finalSection = $script:DocxPortraitSection
    }
    @{ Body = $body.ToString(); Final = $finalSection }
}

$DocxPortraitSection = '<w:sectPr><w:footerReference w:type="default" r:id="rIdFooter"/><w:pgSz w:w="12240" w:h="15840"/><w:pgMar w:top="1152" w:right="1296" w:bottom="1152" w:left="1296" w:header="720" w:footer="720" w:gutter="0"/><w:cols w:space="720"/></w:sectPr>'

# The .docx package (a zip of OpenXML parts) around a body: styles, bullets, the footer (-Footer, with page
# numbers) and the charts. Returns its bytes.
function New-DocxPackage {
    [OutputType([byte[]])]
    param(
        [string]$Body, [string]$FinalSection,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[string]]$Charts,
        [string]$Title, [string]$Subject, [string]$Footer
    )
    $charts = $Charts
    $document = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" ' +
        'xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" ' +
        'xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart"><w:body>{0}{1}</w:body></w:document>') -f $Body, $FinalSection

    $rels = [System.Text.StringBuilder]::new()
    [void]$rels.Append('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">')
    [void]$rels.Append('<Relationship Id="rIdStyles" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>')
    [void]$rels.Append('<Relationship Id="rIdNumbering" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/>')
    [void]$rels.Append('<Relationship Id="rIdFooter" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/footer" Target="footer1.xml"/>')
    $types = [System.Text.StringBuilder]::new()
    [void]$types.Append('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">')
    [void]$types.Append('<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>')
    [void]$types.Append('<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>')
    [void]$types.Append('<Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>')
    [void]$types.Append('<Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>')
    [void]$types.Append('<Override PartName="/word/footer1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml"/>')
    [void]$types.Append('<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>')
    for ($i = 1; $i -le $charts.Count; $i++) {
        [void]$rels.Append("<Relationship Id=""rIdChart$i"" Type=""http://schemas.openxmlformats.org/officeDocument/2006/relationships/chart"" Target=""charts/chart$i.xml""/>")
        [void]$types.Append("<Override PartName=""/word/charts/chart$i.xml"" ContentType=""application/vnd.openxmlformats-officedocument.drawingml.chart+xml""/>")
    }
    [void]$rels.Append('</Relationships>')
    [void]$types.Append('</Types>')

    $created = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', $script:invariant)
    $core = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" ' +
        'xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><dc:title>{0}</dc:title><dc:subject>{1}</dc:subject><dc:creator>HPE Storage Dashboard</dc:creator>' +
        '<dcterms:created xsi:type="dcterms:W3CDTF">{2}</dcterms:created><dcterms:modified xsi:type="dcterms:W3CDTF">{2}</dcterms:modified></cp:coreProperties>') -f
        (ConvertTo-DocxText $Title), (ConvertTo-DocxText $Subject), $created
    $packageRels = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>' +
        '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/></Relationships>'

    $parts = [ordered]@{
        '[Content_Types].xml'          = $types.ToString()
        '_rels/.rels'                  = $packageRels
        'docProps/core.xml'            = $core
        'word/document.xml'            = $document
        'word/_rels/document.xml.rels' = $rels.ToString()
        'word/styles.xml'              = New-DocxStyles
        'word/numbering.xml'           = $script:DocxNumbering
        'word/footer1.xml'             = New-DocxFooter -Text $Footer
    }
    for ($i = 1; $i -le $charts.Count; $i++) { $parts["word/charts/chart$i.xml"] = $charts[$i - 1] }

    $buffer = [System.IO.MemoryStream]::new()
    $zip = [System.IO.Compression.ZipArchive]::new($buffer, [System.IO.Compression.ZipArchiveMode]::Create, $true)
    try {
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        foreach ($name in $parts.Keys) {
            $entry  = $zip.CreateEntry($name, [System.IO.Compression.CompressionLevel]::Optimal)
            $stream = $entry.Open()
            try { $bytes = $utf8.GetBytes([string]$parts[$name]); $stream.Write($bytes, 0, $bytes.Length) }
            finally { $stream.Dispose() }
        }
    }
    finally { $zip.Dispose() }
    , $buffer.ToArray()
}
