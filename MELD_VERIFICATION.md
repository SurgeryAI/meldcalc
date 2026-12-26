# Adult MELD verification

I used the [official HRSA calculator](https://hrsa.unos.org/data/allocation-calculators/meld-calculator) with synthetic birth and listing dates of January 1, 1970 and January 1, 2025. Each row uses the same labs in the live calculator and the local Dart model. Bilirubin and creatinine are in mg/dL, sodium in mEq/L and albumin in g/dL. The first four rows follow Supplementary Table 5, the next eight follow main Table 4 and the final five check boundaries and dialysis.

|Case|Sex|Bili|Na|INR|Alb|Cr|Dialysis|Live OPTN|App uncapped|App allocation|
|---|---|---|---|---|---|---|---|---|---|---|
|1|M|2.5|137|1.4|3.2|1|No|14|14|14|
|2|F|2.5|137|1.4|3.2|1|No|15|15|15|
|3|M|5.7|133|1.8|2.7|1.5|No|26|26|26|
|4|F|5.7|133|1.8|2.7|1.5|No|28|28|28|
|5|M|2.5|131|1|3.8|1.2|No|16|16|16|
|6|F|2.5|131|1|3.8|1.2|No|17|17|17|
|7|M|6|131|1.5|3.5|1.5|No|25|25|25|
|8|M|6|131|1.5|2.2|1.5|No|26|26|26|
|9|F|6|131|1.5|2.2|1.5|No|27|27|27|
|10|M|12|128|2.2|2|1.8|No|34|34|34|
|11|M|12|128|2.2|2|2.8|No|38|38|38|
|12|F|12|128|2.2|2|2.8|No|39|39|39|
|13|M|0.3|145|0.8|4|0.5|No|6|6|6|
|14|M|1|125|1|3.5|1|No|16|16|16|
|15|F|10|125|3|2|3|No|43|43|40|
|16|M|5|123|2|1.3|8|No|37|37|37|
|17|M|2|135|1.2|3|1|Yes|24|24|24|

All 17 uncapped scores matched. Case 15 returned 43 on two live runs. [OPTN policy 9.1.D](https://www.hrsa.gov/sites/default/files/hrsa/optn/optn_policies.pdf#page=186) caps the allocation score at 40. The app shows the uncapped value in the survival panel. The eight original MELD and eight historical MELD-Na scores also matched main Table 4.

## Waitlist mortality

Each pair is **app / published**, in percent. I converted Supplementary Table 5 survival to mortality. Main Table 4 omits day 60. Source is [Kim et al., Gastroenterology 2021](https://sites.duke.edu/gijournalclub/files/2022/02/1-s2.0-S0016508521034697-main.pdf).

|Case|MELD 3.0|30 days|60 days|90 days|
|---|---|---|---|---|
|1|14|0.6 / 0.7|1.3 / 1.3|1.9 / 1.9|
|2|15|0.8 / 0.8|1.5 / 1.6|2.2 / 2.3|
|3|26|5.3 / 5.3|10.1 / 10.1|14.6 / 14.5|
|4|28|7.5 / 7.8|14.1 / 14.7|20.1 / 20.9|
|5|16|0.9 / 0.9|1.8 / —|2.6 / 2.6|
|6|17|1.1 / 1.1|2.1 / —|3.1 / 3.1|
|7|25|4.5 / 4.3|8.6 / —|12.3 / 12.1|
|8|26|5.3 / 5.3|10.1 / —|14.6 / 14.5|
|9|27|6.3 / 6.4|12.0 / —|17.1 / 17.5|
|10|34|20.1 / 19.8|35.6 / —|47.7 / 47.1|
|11|38|36.5 / 35.8|59.1 / —|73.2 / 72.3|
|12|39|41.9 / 41.8|65.6 / —|79.2 / 79.1|

The app matched 10 of 28 printed mortality estimates at one decimal place. The largest displayed difference was 0.9 percentage points. Across all 17 cases I independently evaluated Supplementary Table 4 using the live whole score and baseline survival values 0.981, 0.963 and 0.946. The app matched all 51 calculations within 0.000001 percentage points. The printed equation and examples do not fully agree. The reason is unconfirmed. These comparisons check implementation, not clinical calibration.

